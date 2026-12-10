import { common } from '@kit.AbilityKit';
import {
  ProxyManager,
  ProxyState,
  ProxySnapshot,
  ProxyDiagnostics,
  OpResult,
  PingResult,
  TrafficStats
} from '../mihomo/ProxyManager';
import { Subscriptions, Subscription, SubscriptionData } from '../mihomo/Subscriptions';
import { ParsedNode, ParsedGroup } from '../mihomo/SubscriptionLoader';
import { withAppStrategies, groupNodes, GroupSelection } from '../mihomo/ProxyStrategies';
import { PROXY_TEST_CONCURRENCY, PROXY_TEST_PRESETS, ProxyTestPreset } from '../mihomo/ProxyConstants';
import { AutoSelect, AutoSelectResult } from '../mihomo/AutoSelect';
import { ProxySettingsStore, ProxySettings, ProxyMode } from '../mihomo/ProxySettings';
import {
  getThemePalette,
  ThemePalette,
  RADIUS_CARD,
  RADIUS_BUTTON,
  RADIUS_INPUT,
  RADIUS_CHIP,
  RADIUS_PILL,
  SPACE_XS,
  SPACE_SM,
  SPACE_MD,
  SPACE_LG,
  SPACE_XL,
  springMotion,
  latencyTone,
  latencySoftTone
} from './DesignTokens';

/** 缓存的测速结果最多展示 10 分钟：再旧就不可信了（节点延迟变化很快）。 */
const LATENCY_CACHE_TTL_MS: number = 10 * 60 * 1000;

interface LatencyEntry {
  name: string;
  delay: number;
}

interface LatencyCacheFile {
  at: number;
  entries: LatencyEntry[];
}

/**
 * 代理设置面板（HarmonyOS 7 沉浸光感版）。
 *
 * 视觉结构：
 *   · 顶部状态色氛围光（RUNNING 翠绿 / ERROR 珊瑚 / 其余静默灰）
 *   · 玻璃标题栏：代理控制 + 实时状态徽标 + 圆形关闭按钮
 *   · Hero 状态卡：出口节点 + 电源药丸 + 上传/下载/连接数遥测
 *   · 药丸分段页签：节点与策略 / 订阅与智能
 *   · 节点列表：搜索、排序/测速胶囊、延迟色标、批量测速进度
 *
 * 业务逻辑（ProxyManager 订阅、订阅读写、测速、自动选路）与原实现完全一致，
 * 对外 @Prop / 回调接口保持不变，Index.ets 无需改动。
 */
@Component
export struct ProxySettingsPanel {
  @Prop isDark: boolean = false;
  onClose: () => void = () => {};
  onStateChanged: (state: ProxyState) => void = () => {};
  @State private state: ProxyState = ProxyManager.getState();
  @State private busy: boolean = false;
  @State private loading: boolean = true;
  @State private subs: Subscription[] = [];
  @State private activeId: string = '';
  @State private nodes: ParsedNode[] = [];
  @State private groups: ParsedGroup[] = [];
  @State private selectedGroup: string = '';
  @State private selectedNode: string = '';
  @State private current: string = '';
  /** 内核累计流量：由 refreshCurrent 每 5 秒带回来一次，没有独立定时器。 */
  @State private traffic: TrafficStats | null = null;
  @State private groupNow: Map<string, string> = new Map();
  @State private expanded: Set<string> = new Set();
  @State private pingMap: Map<string, number> = new Map();
  @State private pinging: Set<string> = new Set();
  @State private tab: number = 0;
  /** 顶层药丸页签：0=节点与策略，1=订阅与智能。 */
  @State private section: number = 0;
  @State private visibleCount: number = 24;
  @State private query: string = '';
  @State private sortByDelay: boolean = false;
  @State private showSubscriptions: boolean = false;
  @State private newUrl: string = '';
  @State private errorText: string = '';
  @State private statusText: string = '';
  @State private batchLabel: string = '';
  @State private completed: number = 0;
  @State private total: number = 0;
  // 运行模式（rule / global / direct）：Hero 卡下方的三段药丸切换
  @State private proxyMode: ProxyMode = ProxyManager.getProxyMode();
  @State private modeSwitching: boolean = false;
  // 测速地址：订阅与智能页签里的预设胶囊行
  @State private testUrl: string = '';
  // 运行诊断卡片
  @State private diagExpanded: boolean = false;
  @State private diag: ProxyDiagnostics | null = null;
  @State private diagLoading: boolean = false;
  // 订阅内联重命名
  @State private renamingId: string = '';
  @State private renameDraft: string = '';
  // 导入本地 YAML
  @State private importOpen: boolean = false;
  @State private importName: string = '';
  @State private importYaml: string = '';
  // 智能选路
  @State private autoSelectOnStart: boolean = true;
  @State private autoSwitchOnDegrade: boolean = true;
  @State private refreshAfterSwitch: boolean = true;
  @State private keepAliveInBackground: boolean = true;
  @State private healthIntervalMs: number = 60000;
  @State private autoTesting: boolean = false;
  @State private autoResult: string = '';
  /** 智能选路卡片是否展开（默认展开，用过一次后可收起，把屏幕让给策略组列表）。 */
  @State private showSmart: boolean = true;
  /** 策略组卡片首屏渲染数量：26 个组一次性布局会明显拖慢面板首帧。 */
  @State private visibleGroups: number = 10;
  /**
   * bootstrap 读到的测速缓存原文，等节点列表就绪后再解析（见 applyLatencyCache）。
   * 按订阅 id 分键读取：不同订阅的节点集合不同，共用一个缓存会让切订阅后显示别人的延迟。
   */
  private cachedLatency: string = '';
  private ctx: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private disposed: boolean = false;
  private generation: number = 0;
  private batchGeneration: number = 0;
  private timer: number = 0;
  /** 页签切换时把列表滚回顶部，避免停在上一页的滚动位置。 */
  private scroller: Scroller = new Scroller();
  private readonly listener = (state: ProxyState): void => {
    if (this.disposed) { return; }
    this.state = state;
    this.onStateChanged(state);
    if (state === ProxyState.ERROR) { this.errorText = ProxyManager.getLastError(); }
    if (state !== ProxyState.RUNNING) { this.cancelBatch(); }
  };

  // ---------- 主题 ----------
  private palette(): ThemePalette { return getThemePalette(this.isDark); }
  private pageBg(): string { return this.palette().canvasBg; }
  private cardBg(): string { return this.palette().glassCardBg; }
  private inputBg(): string { return this.palette().inputBg; }
  private primary(): string { return this.palette().textPrimary; }
  private secondary(): string { return this.palette().textSecondary; }
  private muted(): string { return this.palette().textMuted; }
  private accent(): string { return this.palette().accent; }
  private errorColor(): string { return this.palette().danger; }
  private hairline(): string { return this.palette().glassBorder; }
  private dangerSoft(): string { return this.isDark ? '#2EF43F5E' : '#1AE11D48'; }
  private warningSoft(): string { return this.isDark ? '#26F59E0B' : '#1AD97706'; }

  private working(): boolean {
    return this.busy || this.loading || this.state === ProxyState.STARTING || this.state === ProxyState.STOPPING;
  }

  private stateColor(): string {
    if (this.state === ProxyState.RUNNING) { return this.accent(); }
    if (this.state === ProxyState.STARTING || this.state === ProxyState.STOPPING) { return this.palette().warning; }
    if (this.state === ProxyState.ERROR) { return this.errorColor(); }
    return this.palette().idle;
  }

  private stateBadgeLabel(): string {
    if (this.state === ProxyState.RUNNING) { return '运行中'; }
    if (this.state === ProxyState.STARTING || this.state === ProxyState.STOPPING) { return '连接中'; }
    if (this.state === ProxyState.ERROR) { return '异常'; }
    return '未开启';
  }

  private stateBadgeBg(): string {
    if (this.state === ProxyState.RUNNING) { return this.palette().accentSoft; }
    if (this.state === ProxyState.STARTING || this.state === ProxyState.STOPPING) { return this.warningSoft(); }
    if (this.state === ProxyState.ERROR) { return this.dangerSoft(); }
    return this.inputBg();
  }

  private powerLabel(): string {
    if (this.state === ProxyState.STOPPING) { return '关闭代理'; }
    return this.state === ProxyState.RUNNING ? '关闭代理' : '开启代理';
  }

  /** 顶部氛围光的径向渐变停止点：随运行状态换色。 */
  private glowStops(): Array<[ResourceColor, number]> {
    let tone: string = this.palette().idle;
    let alpha: number = 0.08;
    if (this.state === ProxyState.RUNNING) {
      tone = this.accent();
      alpha = 0.20;
    } else if (this.state === ProxyState.STARTING || this.state === ProxyState.STOPPING) {
      tone = this.palette().warning;
      alpha = 0.14;
    } else if (this.state === ProxyState.ERROR) {
      tone = this.errorColor();
      alpha = 0.16;
    }
    const stops: Array<[ResourceColor, number]> = [[tone, alpha], [tone, 0]];
    return stops;
  }

  aboutToAppear(): void {
    const t0: number = Date.now();
    console.info('PERF panel | aboutToAppear');
    this.disposed = false;
    ProxyManager.subscribe(this.listener);
    this.bootstrap();
    // 定时刷新是"尽力而为"：失败不该冒泡成未处理的 Promise 拒绝。
    this.timer = setInterval(() => { this.refreshCurrent().catch(() => {}); }, 5000);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.generation++;
    this.cancelBatch();
    ProxyManager.unsubscribe(this.listener);
    clearInterval(this.timer);
  }

  /** 一行"标题 + 开关"的通用设置项。 */
  @Builder
  private settingRow(title: string, value: boolean, onChange: (on: boolean) => void) {
    Row({ space: SPACE_MD }) {
      Text(title).fontSize(12).fontColor(this.primary()).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: value })
        .selectedColor(this.accent()).enabled(!this.working())
        .onChange((on: boolean) => onChange(on))
        .accessibilityText(title)
    }.width('100%')
  }

  /**
   * 「智能选路」卡片标题行：点标题展开/收起，右侧显示当前动作。
   *
   * 【为什么不接受 open 参数】ArkUI 的 @Builder 值参数不参与状态刷新：
   * 父组件重渲染时 builder 仍用上次捕获的旧值，实测收起后标签还停在"收起"。
   * 这里直接读 this.showSmart，状态变化才会带着文案一起更新。
   */
  @Builder
  private smartHeader() {
    Row({ space: SPACE_SM }) {
      Text('智能选路').fontSize(14).fontWeight(FontWeight.Medium).fontColor(this.primary()).layoutWeight(1)
      Text(this.showSmart ? '收起' : '展开').fontSize(11).fontColor(this.secondary())
    }.width('100%').padding({ top: 2, bottom: 2 })
    .onClick(() => {
      this.showSmart = !this.showSmart;
      this.saveSetting('smartPanelExpanded', this.showSmart);
    })
    .accessibilityText(this.showSmart ? '收起智能选路' : '展开智能选路')
  }

  @Builder
  private intervalButton(label: string, ms: number) {
    Button(label, { type: ButtonType.Normal, stateEffect: true })
      .height(30).fontSize(10)
      .fontColor(this.healthIntervalMs === ms ? Color.White : this.secondary())
      .backgroundColor(this.healthIntervalMs === ms ? this.accent() : this.palette().elevatedBg)
      .borderRadius(RADIUS_CHIP).layoutWeight(1)
      .enabled(!this.working())
      .onClick(() => {
        this.healthIntervalMs = ms;
        this.saveSetting('healthCheckIntervalMs', ms);
      })
      .accessibilityText(label + (this.healthIntervalMs === ms ? '，已选中' : ''))
  }

  private get healthLabel(): string {
    if (this.healthIntervalMs <= 0) { return '已关闭'; }
    if (this.healthIntervalMs < 60000) { return (this.healthIntervalMs / 1000).toString() + ' 秒'; }
    return (this.healthIntervalMs / 60000).toString() + ' 分钟';
  }

  /** 当前测速地址对应的预设名；不是预设时显示主机名。 */
  private testUrlLabel(): string {
    for (let i = 0; i < PROXY_TEST_PRESETS.length; i++) {
      if (PROXY_TEST_PRESETS[i].url === this.testUrl) { return PROXY_TEST_PRESETS[i].label; }
    }
    return this.testUrl.length > 0 ? this.testUrl : '默认';
  }

  @Builder
  private testUrlChip(preset: ProxyTestPreset) {
    Button(preset.label, { type: ButtonType.Normal, stateEffect: true })
      .height(30).fontSize(10)
      .fontColor(this.testUrl === preset.url ? Color.White : this.secondary())
      .backgroundColor(this.testUrl === preset.url ? this.accent() : this.palette().elevatedBg)
      .border({ width: 1, color: this.testUrl === preset.url ? this.accent() : this.hairline() })
      .borderRadius(RADIUS_CHIP).layoutWeight(1)
      .enabled(!this.working())
      .onClick(() => this.chooseTestUrl(preset.url))
      .accessibilityText(preset.label + (this.testUrl === preset.url ? '，已选中' : ''))
  }

  /**
   * 单个设置项落盘。
   *
   * 【并发写法】连续快速拨两个开关时，如果每次都"读-改-写"，两次读到的会是同一份旧快照，
   * 后写的那次把前一次改的键覆盖回去。这里把操作串成一条队列：
   * 每次读到的都是上一次写完之后的存储，不会丢更新。
   * 顺手检查 save() 的返回值 —— 存储初始化失败时它返回 false，
   * 不提示的话用户以为存上了，其实下次打开又变回默认值。
   */
  private saveSetting(key: string, value: boolean | number | string): Promise<void> {
    const task: Promise<void> = this.saveChain.then(async () => {
      await ProxySettingsStore.init(this.ctx);
      const s: ProxySettings = await ProxySettingsStore.load();
      if (key === 'autoSelectOnStart') { s.autoSelectOnStart = value as boolean; }
      else if (key === 'autoSwitchOnDegrade') { s.autoSwitchOnDegrade = value as boolean; }
      else if (key === 'refreshAfterSwitch') { s.refreshAfterSwitch = value as boolean; }
      else if (key === 'keepAliveInBackground') { s.keepAliveInBackground = value as boolean; }
      else if (key === 'healthCheckIntervalMs') { s.healthCheckIntervalMs = value as number; }
      else if (key === 'smartPanelExpanded') { s.smartPanelExpanded = value as boolean; }
      else if (key === 'testUrl') { s.testUrl = value as string; }
      else if (key === 'latencyCache') { s.latencyCache = value as string; }
      const saved: boolean = await ProxySettingsStore.save(s);
      if (!saved && !this.disposed) {
        this.errorText = '设置未能保存，请重启应用后重试';
      }
    }).catch((err: Object) => {
      if (!this.disposed) { this.errorText = '保存设置失败：' + JSON.stringify(err); }
    });
    this.saveChain = task;
    return task;
  }
  /** 设置写入队列的队尾：保证多次快速修改按顺序落盘。 */
  private saveChain: Promise<void> = Promise.resolve();

  /** 手动触发一次自动选路，结果直接展示在面板里。 */
  private async runAutoTest(): Promise<void> {
    if (this.autoTesting || this.working()) { return; }
    // 已经有一轮在跑（启动选路 / 劣化换路）时不排队：排队会让用户再等一整轮，
    // 而那一轮的结果对他同样有效。直接告知"正在进行"。
    if (AutoSelect.isRunning()) {
      this.autoResult = '已在测速中，请稍候…';
      return;
    }
    this.autoTesting = true;
    this.autoResult = '';
    try {
      const result: AutoSelectResult = await AutoSelect.run(this.ctx);
      if (this.disposed) { return; }
      if (result.ok) {
        this.autoResult = '已选择 ' + result.node + '（' + result.latencyMs.toString() + 'ms，共测 ' +
          result.tested.toString() + ' 个）' + (result.switched ? ' · 已切换' : ' · 保持当前');
      } else {
        this.autoResult = '选路失败：' + (result.error ?? '未知原因');
      }
      await this.refreshCurrent();
    } catch (err) {
      // AutoSelect.run 正常不会 reject（内部已兜住），这里兜底避免未处理的 Promise 拒绝。
      if (!this.disposed) { this.autoResult = '选路异常：' + JSON.stringify(err); }
    } finally {
      if (!this.disposed) { this.autoTesting = false; }
    }
  }

  private async bootstrap(): Promise<void> {
    const t0: number = Date.now();
    try {
      await Subscriptions.init(this.ctx);
      // 面板可能在 init/读盘期间就被关闭（用户点开又立刻关掉）：
      // 每个 await 之后都要重新确认存活，否则会把 @State 写进已销毁的组件。
      if (this.disposed) { return; }
      await ProxySettingsStore.init(this.ctx);
      const settings: ProxySettings = await ProxySettingsStore.load();
      if (this.disposed) { return; }
      this.autoSelectOnStart = settings.autoSelectOnStart;
      this.autoSwitchOnDegrade = settings.autoSwitchOnDegrade;
      this.refreshAfterSwitch = settings.refreshAfterSwitch;
      this.keepAliveInBackground = settings.keepAliveInBackground;
      this.healthIntervalMs = settings.healthCheckIntervalMs;
      this.showSmart = settings.smartPanelExpanded;
      this.testUrl = settings.testUrl;
      // 模式以 ProxyManager 的内存副本为准：它可能是刚切换、尚未落盘的最新值。
      this.proxyMode = ProxyManager.getProxyMode();
      await this.loadLocal();
      if (this.disposed) { return; }
      this.showSubscriptions = this.subs.length === 0;
      this.errorText = ProxyManager.getLastError();
      // 面板打开耗时分段：init=读偏好，settings=读开关，local=读盘解析订阅。
      // 用户反馈"点侧栏按钮要两三秒"，先量清楚再优化，避免盲猜。
      console.info('PERF panel | ready ' + (Date.now() - t0).toString() + 'ms');
    } finally {
      if (!this.disposed) { this.loading = false; }
    }
  }
  private refreshMeta(): void {
    // 独立对象让 ArkUI 感知订阅元信息的更新。
    this.subs = Subscriptions.list().map((s: Subscription): Subscription => {
      const copy: Subscription = { id: s.id, name: s.name, url: s.url, lastFetchAt: s.lastFetchAt,
        nodeCount: s.nodeCount, groupCount: s.groupCount,
        updateIntervalHours: s.updateIntervalHours };
      // userInfo 是可选的流量/到期信息：存在才带过去，否则订阅卡片显示不出配额。
      if (s.userInfo !== undefined) { copy.userInfo = s.userInfo; }
      return copy;
    });
    this.activeId = Subscriptions.getActiveId();
    this.selectedGroup = Subscriptions.getActiveGroup();
    this.selectedNode = Subscriptions.getActiveNode();
  }
  private async loadLocal(): Promise<void> {
    this.generation++;
    this.cancelBatch();
    this.pingMap = new Map();
    this.pinging = new Set();
    this.groupNow = new Map();
    this.expanded = new Set();
    this.refreshMeta();
    // 订阅可能刚被切换：测速缓存按订阅 id 分键，切完必须重读，否则会把上一个订阅的
    // 节点延迟套到新订阅上（同名节点碰巧存在时更隐蔽）。
    this.cachedLatency = await ProxySettingsStore.loadLatencyCache(Subscriptions.getActiveId());
    if (this.disposed) { return; }
    const data: SubscriptionData | null = await Subscriptions.getActiveData(this.ctx);
    // 读订阅可能涉及磁盘解析，面板关掉后不该继续写 @State。
    if (this.disposed) { return; }
    this.nodes = data === null ? [] : data.nodes;
    this.groups = data === null || data.nodes.length === 0 ? [] : withAppStrategies(data.nodes, data.groups);
    // 节点列表就绪后再套用缓存：缓存里可能有已删除节点的旧记录，需要按当前节点过滤。
    this.applyLatencyCache();
    if (this.selectedGroup.length === 0 && this.selectedNode.length === 0 && this.nodes.length > 0) {
      this.selectedNode = this.nodes[0].name;
    }
    const now: Map<string, string> = new Map();
    Subscriptions.getGroupSelections().forEach((s: GroupSelection) => now.set(s.group, s.node));
    this.groupNow = now;
    await this.refreshCurrent();
  }
  /**
   * 把持久化的测速结果套回 pingMap。
   *
   * 为什么值得做：104 个节点全量测速要十几秒，而面板每次打开 pingMap 都是空的，
   * 用户看到的全是"测速"按钮。缓存 10 分钟内的结果，打开即有数据可比较。
   * 过期或解析失败一律静默忽略 —— 缓存只是锦上添花，不能因为它让面板打不开。
   */
  private applyLatencyCache(): void {
    if (this.cachedLatency.length === 0) { return; }
    let file: LatencyCacheFile | null = null;
    try {
      file = JSON.parse(this.cachedLatency) as LatencyCacheFile;
    } catch (err) {
      return;
    }
    if (file === null || file.at === undefined || Date.now() - file.at > LATENCY_CACHE_TTL_MS) { return; }
    const map: Map<string, number> = new Map();
    for (let i = 0; i < file.entries.length; i++) {
      const entry: LatencyEntry = file.entries[i];
      // 只接受当前订阅里仍存在的节点，避免节点删了还显示旧延迟。
      if (this.nodes.some((n: ParsedNode) => n.name === entry.name)) {
        map.set(entry.name, entry.delay);
      }
    }
    this.pingMap = map;
  }

  /** 把当前 pingMap 写回设置（fire-and-forget：写失败不影响测速本身）。 */
  private persistLatency(): void {
    const entries: LatencyEntry[] = [];
    this.pingMap.forEach((delay: number, name: string) => { entries.push({ name: name, delay: delay }); });
    if (entries.length === 0) { return; }
    const file: LatencyCacheFile = { at: Date.now(), entries: entries };
    this.cachedLatency = JSON.stringify(file);
    // 按订阅 id 分键写入（同时同步旧全局键，见 ProxySettingsStore.saveLatencyCache）。
    ProxySettingsStore.saveLatencyCache(Subscriptions.getActiveId(), this.cachedLatency).catch(() => {});
  }

  private async refreshCurrent(): Promise<void> {
    if (this.disposed || this.state !== ProxyState.RUNNING || ProxyManager.isBusy()) { return; }
    const generation: number = this.generation;
    let name: string = this.selectedGroup.length > 0 ? this.selectedGroup : this.selectedNode;
    const visited: Set<string> = new Set();
    const now: Map<string, string> = new Map(this.groupNow);
    for (let depth = 0; depth < 12 && name.length > 0 && !visited.has(name); depth++) {
      visited.add(name);
      const snapshot: ProxySnapshot | null = await ProxyManager.snapshot(name);
      if (this.disposed || generation !== this.generation) { return; }
      if (snapshot === null || snapshot.now === undefined || snapshot.now === name) { break; }
      now.set(name, snapshot.now);
      name = snapshot.now;
    }
    this.groupNow = now;
    this.current = name;
    // 流量统计搭这趟已有的 5 秒轮询，不额外开定时器（面板里已经有一个 5s interval）。
    // 先赋值再判存活：上面每轮 snapshot 已经查过 disposed，这里多一次 await，
    // 若中途面板被关掉，写 @State 也只是最后一次无害赋值。
    this.traffic = await ProxyManager.traffic();
  }

  /** 字节数转成人读的短单位；0 显示 0 B。 */
  private bytesText(bytes: number): string {
    if (bytes <= 0) { return '0 B'; }
    if (bytes < 1024) { return bytes.toString() + ' B'; }
    if (bytes < 1024 * 1024) { return (bytes / 1024).toFixed(1) + ' KB'; }
    if (bytes < 1024 * 1024 * 1024) { return (bytes / 1048576).toFixed(1) + ' MB'; }
    return (bytes / 1073741824).toFixed(2) + ' GB';
  }
  private async toggle(on: boolean): Promise<void> {
    if (this.working() || on === (this.state === ProxyState.RUNNING)) { return; }
    this.busy = true;
    this.errorText = '';
    try {
      const result: OpResult = on ? await ProxyManager.enable(this.ctx) : await ProxyManager.disable();
      if (this.disposed) { return; }
      if (!result.ok) { this.errorText = result.error ?? '连接操作失败'; }
      this.state = ProxyManager.getState();
      await this.refreshCurrent();
    } finally { if (!this.disposed) { this.busy = false; } }
  }
  private async choose(group: string, node: string = '', within: string = ''): Promise<void> {
    if (this.working()) { return; }
    this.busy = true;
    this.errorText = '';
    try {
      const result: OpResult = await ProxyManager.select(group, node, within);
      if (this.disposed) { return; }
      if (!result.ok) { this.errorText = result.error ?? '切换失败'; return; }
      this.refreshMeta();
      if (within.length > 0) {
        const now: Map<string, string> = new Map(this.groupNow);
        now.set(within, node);
        this.groupNow = now;
      }
      this.statusText = '已选择出口';
    } finally { if (!this.disposed) { this.busy = false; } }
    await this.refreshCurrent();
  }
  private toggleExpanded(group: ParsedGroup): void {
    const next: Set<string> = new Set(this.expanded);
    if (next.has(group.name)) { next.delete(group.name); } else {
      next.add(group.name);
      this.readGroup(group.name).catch(() => {});
    }
    this.expanded = next;
  }
  private async readGroup(name: string): Promise<void> {
    const generation: number = this.generation;
    const value = await ProxyManager.snapshot(name);
    if (!this.disposed && generation === this.generation && value !== null && value.now !== undefined) {
      const now: Map<string, string> = new Map(this.groupNow);
      now.set(name, value.now);
      this.groupNow = now;
    }
  }
  private cancelBatch(): void {
    this.batchGeneration++;
    this.batchLabel = '';
  }
  private async pingOne(node: ParsedNode): Promise<void> {
    if (this.pinging.has(node.name) || this.state !== ProxyState.RUNNING) { return; }
    const generation: number = this.generation;
    const active: Set<string> = new Set(this.pinging);
    active.add(node.name);
    this.pinging = active;
    try {
      const result: PingResult = await ProxyManager.pingNode(node);
      if (this.disposed || generation !== this.generation) { return; }
      const map: Map<string, number> = new Map(this.pingMap);
      map.set(node.name, result.ok ? result.latencyMs : -1);
      this.pingMap = map;
      // 批量测速时不逐节点落盘：104 个节点会触发 104 次 preferences 读改写，
      // 测速期间明显卡顿。批次结束由 testNodes 统一写一次。
      if (this.batchLabel.length === 0) { this.persistLatency(); }
    } finally {
      if (!this.disposed && generation === this.generation) {
        const next: Set<string> = new Set(this.pinging);
        next.delete(node.name);
        this.pinging = next;
      }
    }
  }
  private async testNodes(nodes: ParsedNode[], label: string): Promise<void> {
    if (this.batchLabel.length > 0 || this.state !== ProxyState.RUNNING || this.working()) { return; }
    const batch: number = ++this.batchGeneration;
    const generation: number = this.generation;
    this.batchLabel = label;
    this.total = nodes.length;
    this.completed = 0;
    let cursor: number = 0;
    const workers: Promise<void>[] = [];
    const work = async (): Promise<void> => {
      while (cursor < nodes.length && !this.disposed && batch === this.batchGeneration && generation === this.generation) {
        const node: ParsedNode = nodes[cursor++];
        await this.pingOne(node);
        if (this.disposed || batch !== this.batchGeneration || generation !== this.generation) { return; }
        this.completed++;
      }
    };
    for (let i = 0; i < Math.min(PROXY_TEST_CONCURRENCY, nodes.length); i++) { workers.push(work()); }
    await Promise.all(workers);
    if (this.disposed || batch !== this.batchGeneration || generation !== this.generation) { return; }
    this.batchLabel = '';
    this.statusText = label + '完成 · ' + this.completed.toString() + ' 个节点';
    this.persistLatency();
    await this.refreshCurrent();
  }
  private async testGroup(group: ParsedGroup): Promise<void> {
    const next: Set<string> = new Set(this.expanded);
    next.add(group.name);
    this.expanded = next;
    await this.testNodes(groupNodes(group, this.groups, this.nodes), '分组测速');
    await this.readGroup(group.name);
  }
  private filteredNodes(): ParsedNode[] {
    const q: string = this.query.trim().toLowerCase();
    const nodes: ParsedNode[] = this.nodes.filter((n: ParsedNode) => n.name.toLowerCase().includes(q));
    if (this.sortByDelay) {
      nodes.sort((a: ParsedNode, b: ParsedNode) => this.delayOrder(a.name) - this.delayOrder(b.name));
    }
    return nodes;
  }
  private filteredGroups(): ParsedGroup[] {
    const q: string = this.query.trim().toLowerCase();
    const list: ParsedGroup[] = this.groups.filter((g: ParsedGroup) => g.name.toLowerCase().includes(q) ||
      g.proxies.some((name: string) => name.toLowerCase().includes(q)));
    // 展示层排序：把「应用 · 负载均衡」总入口提到最前。
    // YAML 里它必须排在各组之后（内核按文件顺序建组，先引用后定义会报 not found），
    // 但面板里用户先看到它、"选国家"入口才符合直觉 —— 只调整渲染顺序，不动配置顺序。
    const root: number = list.findIndex((g: ParsedGroup) => g.name === '应用 · 负载均衡');
    if (root > 0) {
      const head: ParsedGroup = list[root];
      list.splice(root, 1);
      list.unshift(head);
    }
    return list;
  }
  private members(group: ParsedGroup): string[] {
    const q: string = this.query.trim().toLowerCase();
    const members: string[] = group.proxies.filter((name: string) => q.length === 0 ||
      group.name.toLowerCase().includes(q) || name.toLowerCase().includes(q));
    if (this.sortByDelay) { members.sort((a: string, b: string) => this.delayOrder(a) - this.delayOrder(b)); }
    return members;
  }
  private delayOrder(name: string): number {
    const delay: number | undefined = this.pingMap.get(name);
    return delay === undefined ? 1000000 : delay < 0 ? 2000000 : delay;
  }
  private nodeFor(name: string): ParsedNode | undefined { return this.nodes.find((n: ParsedNode) => n.name === name); }
  private testName(name: string): void {
    const node = this.nodeFor(name);
    if (node !== undefined) { this.pingOne(node); }
  }
  private typeLabel(type: string, name: string = ''): string {
    if (type === 'url-test') { return '自动选择'; }
    if (type === 'fallback') { return '故障转移'; }
    if (type === 'load-balance') { return '负载均衡'; }
    // 负载均衡总入口是 select，但它的成员是"各国均衡组"，叫"手动选择"会看不懂。
    if (type === 'select' && name === '应用 · 负载均衡') { return '选国家'; }
    if (type === 'select') { return '手动选择'; }
    return type;
  }
  private latencyText(name: string): string {
    if (this.pinging.has(name)) { return '测试中'; }
    const delay: number | undefined = this.pingMap.get(name);
    return delay === undefined ? '测速' : delay < 0 ? '超时' : delay.toString() + ' ms';
  }
  private latencyColor(name: string): string {
    return latencyTone(this.pingMap.get(name), this.palette());
  }
  private latencyBg(name: string): string {
    return latencySoftTone(this.pingMap.get(name), this.isDark);
  }
  private stateLabel(): string {
    if (this.state === ProxyState.STARTING) { return '正在连接'; }
    if (this.state === ProxyState.STOPPING) { return '正在断开'; }
    if (this.state === ProxyState.RUNNING) { return '代理已连接'; }
    if (this.state === ProxyState.ERROR) { return '连接需要重试'; }
    return '代理未开启';
  }
  private activeName(): string {
    return this.subs.find((s: Subscription) => s.id === this.activeId)?.name ?? '未选择订阅';
  }
  private updatedAt(s: Subscription): string {
    if (s.lastFetchAt === 0) { return '尚未更新'; }
    const d: Date = new Date(s.lastFetchAt);
    return '更新于 ' + (d.getMonth() + 1).toString() + '/' + d.getDate().toString() + ' ' +
      d.getHours().toString().padStart(2, '0') + ':' + d.getMinutes().toString().padStart(2, '0');
  }
  private async syncRuntime(): Promise<void> {
    if (ProxyManager.getState() === ProxyState.RUNNING) {
      const result = await ProxyManager.restartIfRunning(this.ctx);
      // 重启内核可能要几秒，期间面板可能已被关闭：之后不再写 @State。
      if (this.disposed) { return; }
      if (!result.ok) { this.errorText = result.error ?? '应用订阅失败'; }
    }
    if (this.disposed) { return; }
    this.state = ProxyManager.getState();
    await this.loadLocal();
  }
  private async addSubscription(): Promise<void> {
    if (this.working()) { return; }
    const url: string = this.newUrl.trim();
    if (!/^https?:\/\/[^\s]+$/i.test(url)) { this.errorText = '请输入有效的 HTTP 或 HTTPS 订阅链接'; return; }
    this.busy = true;
    this.errorText = '';
    try {
      const sub: Subscription | null = await Subscriptions.add(url);
      if (this.disposed) { return; }
      if (sub === null) { this.errorText = '订阅添加失败'; return; }
      // 相同链接不重复新增：Subscriptions.add 返回已有订阅并带 duplicate 标记。
      // 直接切到它并提示，而不是再下载一遍、悄悄多出一条重复项。
      if (sub.duplicate === true) {
        this.newUrl = '';
        this.refreshMeta();
        this.statusText = '该订阅已存在：' + sub.name;
        return;
      }
      const result = await Subscriptions.fetch(this.ctx, sub.id, false);
      if (this.disposed) { return; }
      if (!result.ok) { this.errorText = result.error ?? '下载失败，请重试更新'; this.refreshMeta(); return; }
      await Subscriptions.setActive(sub.id);
      if (this.disposed) { return; }
      this.newUrl = '';
      await this.syncRuntime();
      if (this.disposed) { return; }
      this.statusText = '订阅已保存到本地';
    } catch (err) {
      if (!this.disposed) { this.errorText = err instanceof Error ? err.message : '订阅添加失败'; }
    } finally { if (!this.disposed) { this.busy = false; } }
  }
  private async switchSubscription(id: string): Promise<void> {
    if (this.working() || id === this.activeId) { return; }
    this.busy = true;
    this.errorText = '';
    try {
      const data = await Subscriptions.loadCached(this.ctx, id);
      if (this.disposed) { return; }
      if (data === null || data.nodes.length === 0) { this.errorText = '该订阅没有本地节点，请先更新'; return; }
      await Subscriptions.setActive(id);
      if (this.disposed) { return; }
      await this.syncRuntime();
    } finally { if (!this.disposed) { this.busy = false; } }
  }
  private async refreshSubscription(id: string): Promise<void> {
    if (this.working()) { return; }
    this.busy = true;
    this.errorText = '';
    try {
      const result = await Subscriptions.fetch(this.ctx, id, false);
      if (this.disposed) { return; }
      if (!result.ok) { this.errorText = result.error ?? '订阅更新失败，已保留本地节点'; return; }
      if (id === this.activeId) { await this.syncRuntime(); } else { this.refreshMeta(); }
      if (this.disposed) { return; }
      this.statusText = '订阅已更新';
    } finally { if (!this.disposed) { this.busy = false; } }
  }
  private confirmRemove(s: Subscription): void {
    this.getUIContext().showAlertDialog({ title: '删除订阅', message: '删除“' + s.name + '”？',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '删除', action: () => { this.removeSubscription(s.id); } } });
  }
  private async removeSubscription(id: string): Promise<void> {
    if (this.working()) { return; }
    this.busy = true;
    try {
      const active: boolean = id === this.activeId;
      if (active && ProxyManager.getState() === ProxyState.RUNNING) {
        const stopped = await ProxyManager.disable();
        if (this.disposed) { return; }
        if (!stopped.ok) { this.errorText = stopped.error ?? '关闭代理失败'; return; }
      }
      await Subscriptions.remove(id);
      if (this.disposed) { return; }
      await this.loadLocal();
      if (this.disposed) { return; }
      if (active) { this.statusText = '订阅已删除，请确认新订阅后开启代理'; }
    } finally { if (!this.disposed) { this.busy = false; } }
  }

  /**
   * 切换运行模式（规则 / 全局 / 直连）。
   *
   * 先乐观更新药丸，再落盘并热切换内核；失败回滚到切换前的值。
   * 内核未运行时 setProxyMode 只落盘，下次启动生成配置时生效（界面无需重启内核）。
   */
  private async switchMode(mode: ProxyMode): Promise<void> {
    if (this.modeSwitching || mode === this.proxyMode) { return; }
    const previous: ProxyMode = this.proxyMode;
    this.proxyMode = mode;
    this.modeSwitching = true;
    this.errorText = '';
    try {
      const result: OpResult = await ProxyManager.setProxyMode(this.ctx, mode);
      if (this.disposed) { return; }
      if (!result.ok) {
        this.proxyMode = previous;
        this.errorText = result.error ?? '切换代理模式失败';
        return;
      }
      this.proxyMode = ProxyManager.getProxyMode();
      if (result.warning !== undefined && result.warning.length > 0) {
        this.statusText = result.warning;
      } else {
        this.statusText = '运行模式已切换为' + this.modeLabel(mode);
      }
    } catch (err) {
      if (!this.disposed) {
        this.proxyMode = previous;
        this.errorText = '切换代理模式失败';
      }
    } finally {
      if (!this.disposed) { this.modeSwitching = false; }
    }
  }

  private modeLabel(mode: ProxyMode): string {
    if (mode === 'global') { return '全局'; }
    if (mode === 'direct') { return '直连'; }
    return '规则';
  }

  /** 选择测速地址：落盘到 ProxySettings.testUrl，后续单点/批量测速自动使用。 */
  private chooseTestUrl(url: string): void {
    if (url === this.testUrl) { return; }
    this.testUrl = url;
    this.saveSetting('testUrl', url);
    this.statusText = '测速地址已更新';
  }

  /** 展开/收起运行诊断；展开时拉一次最新快照。 */
  private toggleDiagnostics(): void {
    this.diagExpanded = !this.diagExpanded;
    if (this.diagExpanded) { this.refreshDiagnostics(); }
  }

  private async refreshDiagnostics(): Promise<void> {
    if (this.diagLoading) { return; }
    this.diagLoading = true;
    try {
      const snapshot: ProxyDiagnostics = await ProxyManager.getDiagnosticsSnapshot();
      if (!this.disposed) { this.diag = snapshot; }
    } catch (err) {
      // 诊断快照内部已兜底，这里只防极端异常；不打断面板。
    } finally {
      if (!this.disposed) { this.diagLoading = false; }
    }
  }

  private beginRename(s: Subscription): void {
    this.renamingId = s.id;
    this.renameDraft = s.name;
    this.errorText = '';
  }

  private cancelRename(): void {
    this.renamingId = '';
    this.renameDraft = '';
  }

  private async commitRename(): Promise<void> {
    const id: string = this.renamingId;
    const name: string = this.renameDraft.trim();
    if (id.length === 0) { return; }
    if (name.length === 0) { this.errorText = '订阅名称不能为空'; return; }
    const ok: boolean = await Subscriptions.rename(this.ctx, id, name);
    if (this.disposed) { return; }
    if (!ok) { this.errorText = '重命名失败'; return; }
    this.cancelRename();
    this.refreshMeta();
    this.statusText = '订阅已重命名';
  }

  private openImport(): void {
    this.importOpen = true;
    this.errorText = '';
  }

  private closeImport(): void {
    this.importOpen = false;
    this.importName = '';
    this.importYaml = '';
  }

  /** 导入粘贴的 Clash / Mihomo YAML：与网络订阅共用同一套解析与启用流程。 */
  private async submitImport(): Promise<void> {
    if (this.working()) { return; }
    const text: string = this.importYaml.trim();
    if (text.length === 0) { this.errorText = '请粘贴 Clash / Mihomo YAML 内容'; return; }
    this.busy = true;
    this.errorText = '';
    try {
      const sub: Subscription | null = await Subscriptions.importYaml(this.ctx, this.importName.trim(), text);
      if (this.disposed) { return; }
      if (sub === null) { this.errorText = 'YAML 解析失败：请确认包含 proxies 段'; return; }
      await Subscriptions.setActive(sub.id);
      if (this.disposed) { return; }
      this.closeImport();
      await this.syncRuntime();
      if (this.disposed) { return; }
      this.statusText = '已导入本地订阅';
    } finally {
      if (!this.disposed) { this.busy = false; }
    }
  }

  /** 订阅流量：已用 / 总量（GB）。没有 userInfo 或总量为 0 时返回空串。 */
  private subUsageText(s: Subscription): string {
    const info = s.userInfo;
    if (info === undefined || info.totalBytes <= 0) { return ''; }
    const used: number = info.uploadBytes + info.downloadBytes;
    return this.gbText(used) + ' / ' + this.gbText(info.totalBytes) + ' GB';
  }

  private gbText(bytes: number): string {
    const gb: number = bytes / 1073741824;
    return gb >= 10 ? gb.toFixed(0) : gb.toFixed(1);
  }

  /** 订阅到期日；未声明到期时间时返回空串。 */
  private subExpiryText(s: Subscription): string {
    const info = s.userInfo;
    if (info === undefined || info.expireEpochSec <= 0) { return ''; }
    const d: Date = new Date(info.expireEpochSec * 1000);
    const month: string = (d.getMonth() + 1).toString().padStart(2, '0');
    const day: string = d.getDate().toString().padStart(2, '0');
    return '到期 ' + d.getFullYear().toString() + '/' + month + '/' + day;
  }

  // ==================== UI ====================

  /** 顶部标题栏：标题 + 实时状态徽标 + 圆形玻璃关闭按钮。 */
  @Builder
  private headerBar() {
    Row({ space: SPACE_SM }) {
      Column({ space: 2 }) {
        Text('代理控制').fontSize(22).fontWeight(FontWeight.Bold).fontColor(this.primary())
        Text(this.activeName()).fontSize(10).fontColor(this.muted()).maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Row({ space: 5 }) {
        Circle().width(6).height(6).fill(this.stateColor())
        Text(this.stateBadgeLabel()).fontSize(11).fontWeight(FontWeight.Medium).fontColor(this.stateColor())
      }
      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
      .backgroundColor(this.stateBadgeBg())
      .borderRadius(RADIUS_PILL)
      .accessibilityText('代理状态 ' + this.stateBadgeLabel())

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(15)
          .fontColor([this.secondary()])
      }
      .width(34)
      .height(34)
      .backgroundColor(this.palette().inputBg)
      .border({ width: 1, color: this.hairline() })
      .onClick(() => this.onClose())
      .accessibilityText('关闭代理设置')
    }
    .width('100%')
    .padding({ left: SPACE_XL, right: SPACE_XL, top: SPACE_SM, bottom: SPACE_MD })
  }

  /** 电源药丸：运行中为实心翠绿，未运行为浅翠绿；启停期间显示加载圈。 */
  @Builder
  private powerPill() {
    Button({ type: ButtonType.Capsule, stateEffect: true }) {
      Row({ space: 6 }) {
        if (this.state === ProxyState.STARTING || this.state === ProxyState.STOPPING) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(this.accent())
        }
        Text(this.powerLabel())
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.state === ProxyState.RUNNING ? Color.White : this.accent())
          .maxLines(1)
      }
    }
    .height(34)
    .padding({ left: 14, right: 14 })
    .backgroundColor(this.state === ProxyState.RUNNING ? this.accent() : this.palette().accentSoft)
    .borderRadius(RADIUS_PILL)
    .enabled(!this.working() && this.nodes.length > 0)
    .opacity(this.working() || this.nodes.length === 0 ? 0.6 : 1)
    .onClick(() => this.toggle(this.state !== ProxyState.RUNNING))
    .accessibilityText(this.powerLabel())
  }

  @Builder
  private telemetryCell(label: string, value: string) {
    Column({ space: 3 }) {
      Text(label).fontSize(10).fontColor(this.muted())
      Text(value)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.primary())
        .fontFeature('"tnum" 1')
        .maxLines(1)
    }
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Start)
  }

  /** Hero 状态卡：状态点 + 当前出口 + 电源药丸 + 三列遥测。 */
  @Builder
  private heroCard() {
    Column({ space: SPACE_MD }) {
      Row({ space: SPACE_MD }) {
        Stack() {
          if (this.state === ProxyState.RUNNING) {
            Circle().width(18).height(18).fill(this.stateColor()).opacity(0.18)
          }
          Circle().width(9).height(9).fill(this.stateColor())
        }
        .width(20)
        .height(20)

        Column({ space: 2 }) {
          Text(this.stateLabel()).fontSize(10).fontColor(this.stateColor())
          Text(this.current.length > 0 ? this.current : '未选择节点')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.primary())
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        this.powerPill()
      }
      .width('100%')

      if (this.state === ProxyState.RUNNING && this.traffic !== null) {
        Divider().color(this.hairline()).strokeWidth(1)
        Row({ space: SPACE_SM }) {
          this.telemetryCell('上传', this.bytesText(this.traffic.uploadTotal))
          this.telemetryCell('下载', this.bytesText(this.traffic.downloadTotal))
          this.telemetryCell('连接数', this.traffic.activeConnections.toString())
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(SPACE_LG)
    .backgroundColor(this.cardBg())
    .borderRadius(RADIUS_CARD)
    .border({ width: 1, color: this.hairline() })
    .shadow({
      radius: 18,
      color: this.isDark ? '#4D000000' : '#120F172A',
      offsetX: 0,
      offsetY: 6
    })
  }

  @Builder
  private modePill(mode: ProxyMode, label: string) {
    Button(label, { type: ButtonType.Normal, stateEffect: true })
      .layoutWeight(1)
      .height(32)
      .fontSize(12)
      .fontWeight(this.proxyMode === mode ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.proxyMode === mode ? Color.White : this.secondary())
      .backgroundColor(this.proxyMode === mode ? this.accent() : Color.Transparent)
      .borderRadius(RADIUS_PILL)
      .enabled(!this.working() && !this.modeSwitching)
      .onClick(() => this.switchMode(mode))
      .accessibilityText('运行模式 ' + label + (this.proxyMode === mode ? '，已选中' : ''))
  }

  /**
   * 运行模式三段药丸（规则 / 全局 / 直连）。
   *
   * 放在 Hero 卡正下方而不是塞进卡内：Hero 卡已在 RUNNING 时展示三列遥测，
   * 再挤一排按钮会让 320vp 的窄屏换行。独立一条也让「切换模式」这个高频动作更易点中。
   */
  @Builder
  private modeSwitcher() {
    Row({ space: SPACE_XS }) {
      this.modePill('rule', '规则')
      this.modePill('global', '全局')
      this.modePill('direct', '直连')
    }
    .width('100%')
    .padding(4)
    .backgroundColor(this.inputBg())
    .borderRadius(RADIUS_PILL)
    .opacity(this.working() || this.modeSwitching ? 0.6 : 1)
  }

  @Builder
  private segmentTab(label: string, index: number) {
    Button(label, { type: ButtonType.Normal, stateEffect: false })
      .layoutWeight(1)
      .height(36)
      .fontSize(13)
      .fontWeight(this.section === index ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.section === index ? this.primary() : this.secondary())
      .backgroundColor(this.section === index ? this.palette().elevatedBg : Color.Transparent)
      .borderRadius(RADIUS_PILL)
      .onClick(() => {
        if (this.section === index) { return; }
        this.getUIContext().animateTo({ curve: springMotion() }, () => {
          this.section = index;
        });
        this.scroller.scrollEdge(Edge.Top);
      })
      .accessibilityText(label + (this.section === index ? '，已选中' : ''))
  }

  /** 顶层两段式药丸页签。 */
  @Builder
  private segmentedBar() {
    Row({ space: SPACE_XS }) {
      this.segmentTab('节点与策略', 0)
      this.segmentTab('订阅与智能', 1)
    }
    .width('100%')
    .padding(4)
    .backgroundColor(this.inputBg())
    .borderRadius(RADIUS_PILL)
  }

  @Builder
  private errorBanner() {
    Row({ space: SPACE_SM }) {
      SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
        .fontSize(14)
        .fontColor([this.errorColor()])
      Text(this.errorText)
        .fontSize(12)
        .fontColor(this.errorColor())
        .layoutWeight(1)
        .maxLines(3)
    }
    .width('100%')
    .padding(SPACE_MD)
    .backgroundColor(this.dangerSoft())
    .borderRadius(RADIUS_INPUT)
  }

  @Builder
  private listTab(label: string, index: number, count: number) {
    Button(label + ' ' + count.toString(), { type: ButtonType.Normal, stateEffect: false })
      .layoutWeight(1)
      .height(32)
      .fontSize(12)
      .fontWeight(this.tab === index ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.tab === index ? this.accent() : this.secondary())
      .backgroundColor(this.tab === index ? this.palette().elevatedBg : Color.Transparent)
      .borderRadius(RADIUS_PILL)
      .onClick(() => {
        if (this.tab === index) { return; }
        this.getUIContext().animateTo({ curve: springMotion() }, () => {
          this.visibleCount = 24;
          this.visibleGroups = 10;
          this.tab = index;
        });
      })
      .accessibilityText(label + '，' + count.toString() + ' 项' + (this.tab === index ? '，已选中' : ''))
  }

  @Builder
  private searchBar() {
    Row({ space: SPACE_SM }) {
      SymbolGlyph($r('sys.symbol.magnifyingglass'))
        .fontSize(15)
        .fontColor([this.muted()])
      TextInput({ text: this.query, placeholder: '搜索分组或节点' })
        .layoutWeight(1)
        .height(38)
        .fontSize(13)
        .fontColor(this.primary())
        .placeholderColor(this.muted())
        .backgroundColor(Color.Transparent)
        .borderRadius(0)
        .padding({ left: 0, right: 0 })
        .onChange((value: string) => {
          this.query = value;
          this.visibleCount = 24;
          this.visibleGroups = 10;
        })
    }
    .width('100%')
    .height(44)
    .padding({ left: SPACE_MD, right: SPACE_MD })
    .backgroundColor(this.inputBg())
    .borderRadius(RADIUS_INPUT)
    .border({ width: 1, color: this.hairline() })
  }

  @Builder
  private capsuleChip(label: string, active: boolean, enabled: boolean, onTap: () => void, a11y: string) {
    Button(label, { type: ButtonType.Capsule, stateEffect: true })
      .height(32)
      .fontSize(11)
      .fontWeight(FontWeight.Medium)
      .fontColor(active ? this.accent() : this.secondary())
      .backgroundColor(active ? this.palette().accentSoft : this.palette().elevatedBg)
      .border({ width: 1, color: active ? this.accent() : this.hairline() })
      .padding({ left: 12, right: 12 })
      .enabled(enabled)
      .opacity(enabled ? 1 : 0.5)
      .onClick(onTap)
      .accessibilityText(a11y)
  }

  @Builder
  private batchProgress() {
    Column({ space: SPACE_SM }) {
      Row() {
        Text(this.batchLabel).fontSize(11).fontColor(this.accent()).layoutWeight(1)
        Text(this.completed.toString() + ' / ' + this.total.toString())
          .fontSize(11)
          .fontColor(this.secondary())
          .fontFeature('"tnum" 1')
      }
      .width('100%')
      Progress({ value: this.completed, total: Math.max(1, this.total), type: ProgressType.Linear })
        .width('100%')
        .height(4)
        .color(this.accent())
        .backgroundColor(this.inputBg())
        .style({ strokeWidth: 4 })
        .borderRadius(RADIUS_PILL)
    }
    .width('100%')
    .padding(SPACE_MD)
    .backgroundColor(this.cardBg())
    .borderRadius(RADIUS_INPUT)
    .border({ width: 1, color: this.hairline() })
  }

  @Builder
  private moreButton(label: string, action: () => void) {
    Button(label, { type: ButtonType.Normal, stateEffect: true })
      .width('100%')
      .height(40)
      .fontSize(12)
      .fontColor(this.accent())
      .backgroundColor(this.palette().accentSoft)
      .borderRadius(RADIUS_BUTTON)
      .onClick(action)
      .accessibilityText(label)
  }

  @Builder
  private emptyHint(text: string) {
    Text(text)
      .fontSize(12)
      .fontColor(this.muted())
      .width('100%')
      .textAlign(TextAlign.Center)
      .padding(SPACE_XL)
  }

  /** 延迟药丸：<150 绿 / <350 琥珀 / >=350 珊瑚 / 超时珊瑚。 */
  @Builder
  delayButton(name: string) {
    Button(this.latencyText(name), { type: ButtonType.Capsule, stateEffect: true })
      .fontSize(10)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.latencyColor(name))
      .backgroundColor(this.latencyBg(name))
      .borderRadius(RADIUS_PILL)
      .height(26)
      .constraintSize({ minWidth: 56 })
      .padding({ left: 10, right: 10 })
      .enabled(this.state === ProxyState.RUNNING && !this.working() && !this.pinging.has(name))
      .opacity(this.state === ProxyState.RUNNING && !this.working() ? 1 : 0.55)
      .onClick(() => this.testName(name))
      .accessibilityText(name + '，延迟 ' + this.latencyText(name) + '，点击测速')
  }

  @Builder
  groupCard(group: ParsedGroup) {
    Column({ space: SPACE_MD }) {
      Row({ space: SPACE_SM }) {
        Column({ space: 3 }) {
          Text(group.name)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.selectedGroup === group.name ? this.accent() : this.primary())
            .maxLines(2)
          Text(this.typeLabel(group.type, group.name) + ' · ' + group.proxies.length.toString() + ' 项')
            .fontSize(10)
            .fontColor(this.muted())
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        .onClick(() => this.toggleExpanded(group))
        .accessibilityText('展开或收起策略组 ' + group.name)

        Button(this.selectedGroup === group.name ? '使用中' : '使用',
          { type: ButtonType.Capsule, stateEffect: true })
          .height(30)
          .fontSize(11)
          .fontColor(this.selectedGroup === group.name ? Color.White : this.accent())
          .backgroundColor(this.selectedGroup === group.name ? this.accent() : this.palette().accentSoft)
          .borderRadius(RADIUS_PILL)
          .enabled(!this.working() && this.selectedGroup !== group.name)
          .onClick(() => this.choose(group.name))
          .accessibilityText('使用策略组 ' + group.name)
      }
      .width('100%')

      if (this.expanded.has(group.name)) {
        Divider().color(this.hairline()).strokeWidth(1)
        Row({ space: SPACE_SM }) {
          Text('当前：' + (this.groupNow.get(group.name) ?? (group.proxies[0] ?? '等待选择')))
            .fontSize(11)
            .fontColor(this.accent())
            .layoutWeight(1)
            .maxLines(2)
          Button('整组测速', { type: ButtonType.Capsule, stateEffect: true })
            .height(30)
            .fontSize(11)
            .fontColor(this.secondary())
            .backgroundColor(this.inputBg())
            .borderRadius(RADIUS_PILL)
            .enabled(!this.working() && this.state === ProxyState.RUNNING && this.batchLabel.length === 0)
            .onClick(() => this.testGroup(group))
            .accessibilityText('整组测速 ' + group.name)
        }
        .width('100%')

        Column({ space: 2 }) {
          ForEach(this.members(group), (name: string) => {
            Row({ space: SPACE_SM }) {
              Column()
                .width(3)
                .height(18)
                .backgroundColor(this.groupNow.get(group.name) === name ? this.accent() : Color.Transparent)
                .borderRadius(2)
              Text(name)
                .fontSize(12)
                .fontWeight(this.groupNow.get(group.name) === name ? FontWeight.Medium : FontWeight.Normal)
                .fontColor(this.groupNow.get(group.name) === name ? this.accent() : this.primary())
                .layoutWeight(1)
                .maxLines(2)
                .onClick(() => {
                  if (group.type === 'select') { this.choose(group.name, name, group.name); }
                })
                .accessibilityText('选择节点 ' + name)
              if (this.nodeFor(name) !== undefined) {
                this.delayButton(name)
              } else {
                Text(this.groups.some((g: ParsedGroup) => g.name === name) ? '子策略' : name)
                  .fontSize(10)
                  .fontColor(this.muted())
              }
            }
            .width('100%')
            .padding({ left: SPACE_SM, right: SPACE_SM, top: 6, bottom: 6 })
            .backgroundColor(this.groupNow.get(group.name) === name ?
              this.palette().accentSoft : Color.Transparent)
            .borderRadius(RADIUS_CHIP)
          }, (name: string) => name)
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(SPACE_MD)
    .backgroundColor(this.cardBg())
    .borderRadius(RADIUS_CARD)
    .border({
      width: 1,
      color: this.selectedGroup === group.name ? this.accent() : this.hairline()
    })
  }

  @Builder
  private nodeCard(node: ParsedNode) {
    Row({ space: SPACE_SM }) {
      Column()
        .width(3)
        .height(26)
        .backgroundColor(this.selectedNode === node.name ? this.accent() : Color.Transparent)
        .borderRadius(2)
      Column({ space: 2 }) {
        Text(node.name)
          .fontSize(13)
          .fontWeight(this.selectedNode === node.name ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.selectedNode === node.name ? this.accent() : this.primary())
          .maxLines(2)
        Text(node.type.toUpperCase()).fontSize(9).fontColor(this.muted())
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .onClick(() => this.choose('', node.name))
      .accessibilityText('选择节点 ' + node.name)

      this.delayButton(node.name)
    }
    .width('100%')
    .padding({ left: SPACE_MD, right: SPACE_MD, top: SPACE_SM, bottom: SPACE_SM })
    .backgroundColor(this.selectedNode === node.name ? this.palette().accentSoft : this.cardBg())
    .borderRadius(RADIUS_INPUT)
    .border({
      width: 1,
      color: this.selectedNode === node.name ? this.accent() : this.hairline()
    })
  }

  /** 节点与策略页签：搜索 + 排序/测速 + 分组/节点列表。 */
  @Builder
  private nodesSection() {
    Column({ space: SPACE_MD }) {
      if (this.nodes.length === 0) {
        this.emptyHint(this.loading ? '正在读取本地订阅…' : '前往「订阅与智能」添加订阅后即可选择节点')
      } else {
        Row({ space: SPACE_XS }) {
          this.listTab('策略分组', 0, this.groups.length)
          this.listTab('全部节点', 1, this.nodes.length)
        }
        .width('100%')
        .padding(3)
        .backgroundColor(this.inputBg())
        .borderRadius(RADIUS_PILL)

        this.searchBar()

        Row({ space: SPACE_SM }) {
          this.capsuleChip(this.sortByDelay ? '按延迟排序 ✓' : '按延迟排序', this.sortByDelay, true,
            () => { this.sortByDelay = !this.sortByDelay; }, '按延迟排序')
          Blank()
          this.capsuleChip(this.batchLabel.length > 0 ? '取消测速' : '一键测速',
            this.batchLabel.length > 0,
            !this.working() && this.state === ProxyState.RUNNING,
            () => {
              if (this.batchLabel.length > 0) {
                this.cancelBatch();
              } else {
                this.testNodes(this.filteredNodes(), '全部测速');
              }
            },
            this.batchLabel.length > 0 ? '取消测速' : '一键测速')
        }
        .width('100%')

        if (this.batchLabel.length > 0) {
          this.batchProgress()
        }

        if (this.tab === 0) {
          // 分批渲染：26 个分组卡片（每张还有嵌套行）一次性布局，首帧会明显卡顿。
          // 先出 10 个，剩下的用户滑到底再补 —— 和“全部节点”页签的处理方式一致。
          ForEach(this.filteredGroups().slice(0, this.visibleGroups),
            (group: ParsedGroup) => { this.groupCard(group) }, (g: ParsedGroup) => g.name)
          if (this.filteredGroups().length > this.visibleGroups) {
            this.moreButton('显示更多分组', () => { this.visibleGroups += 10; })
          }
          if (this.filteredGroups().length === 0) {
            this.emptyHint('没有匹配的分组')
          }
        } else {
          ForEach(this.filteredNodes().slice(0, this.visibleCount),
            (node: ParsedNode) => { this.nodeCard(node) }, (node: ParsedNode) => node.name)
          if (this.filteredNodes().length > this.visibleCount) {
            this.moreButton('显示更多', () => { this.visibleCount += 24; })
          }
          if (this.filteredNodes().length === 0) {
            this.emptyHint('没有匹配的节点')
          }
        }
      }
    }
    .width('100%')
  }

  /** 订阅项：名称/元信息一行，操作按钮独立一行并用 8vp 间距隔开，避免互相贴住。 */
  @Builder
  private subscriptionRow(s: Subscription) {
    Column({ space: SPACE_SM }) {
      if (this.renamingId === s.id) {
        // 内联重命名：输入框 + 保存/取消，不弹出额外弹窗，保持列表上下文。
        Row({ space: SPACE_SM }) {
          TextInput({ text: this.renameDraft, placeholder: '订阅名称' })
            .layoutWeight(1)
            .height(34)
            .fontSize(12)
            .fontColor(this.primary())
            .placeholderColor(this.muted())
            .backgroundColor(this.palette().elevatedBg)
            .borderRadius(RADIUS_INPUT)
            .border({ width: 1, color: this.accent() })
            .onChange((value: string) => { this.renameDraft = value; })
            .onSubmit(() => this.commitRename())
          Button('保存', { type: ButtonType.Capsule, stateEffect: true })
            .height(30)
            .fontSize(10)
            .fontColor(Color.White)
            .backgroundColor(this.accent())
            .borderRadius(RADIUS_PILL)
            .enabled(this.renameDraft.trim().length > 0)
            .onClick(() => this.commitRename())
            .accessibilityText('保存订阅名称')
          Button('取消', { type: ButtonType.Capsule, stateEffect: true })
            .height(30)
            .fontSize(10)
            .fontColor(this.secondary())
            .backgroundColor(this.palette().elevatedBg)
            .borderRadius(RADIUS_PILL)
            .onClick(() => this.cancelRename())
            .accessibilityText('取消重命名')
        }
        .width('100%')
      } else {
        Row({ space: SPACE_SM }) {
          Circle().width(6).height(6).fill(s.id === this.activeId ? this.accent() : this.palette().idle)
          Text(s.name)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(s.id === this.activeId ? this.accent() : this.primary())
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (s.id === this.activeId) {
            Text('使用中')
              .fontSize(9)
              .fontColor(this.accent())
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .backgroundColor(this.palette().accentSoft)
              .borderRadius(RADIUS_PILL)
          }
          // 重命名入口：进入内联重命名
          Button('重命名', { type: ButtonType.Capsule, stateEffect: true })
            .height(26)
            .fontSize(10)
            .fontColor(this.secondary())
            .backgroundColor(this.palette().elevatedBg)
            .borderRadius(RADIUS_PILL)
            .padding({ left: 10, right: 10 })
            .enabled(!this.working())
            .onClick(() => this.beginRename(s))
            .accessibilityText('重命名订阅 ' + s.name)
        }
        .width('100%')
      }

      Text(s.nodeCount.toString() + ' 节点 · ' + s.groupCount.toString() + ' 分组 · ' + this.updatedAt(s))
        .fontSize(10)
        .fontColor(this.muted())
        .width('100%')

      if (this.subUsageText(s).length > 0 || this.subExpiryText(s).length > 0) {
        Row({ space: SPACE_SM }) {
          if (this.subUsageText(s).length > 0) {
            Text('流量 ' + this.subUsageText(s))
              .fontSize(10)
              .fontColor(this.secondary())
              .maxLines(1)
              .layoutWeight(1)
          }
          if (this.subExpiryText(s).length > 0) {
            Text(this.subExpiryText(s))
              .fontSize(10)
              .fontColor(this.secondary())
              .maxLines(1)
          }
        }
        .width('100%')
      }

      Row({ space: 8 }) {
        Button(s.id === this.activeId ? '使用中' : '使用', { type: ButtonType.Capsule, stateEffect: true })
          .layoutWeight(1)
          .height(30)
          .fontSize(10)
          .fontColor(s.id === this.activeId ? this.muted() : this.accent())
          .backgroundColor(this.palette().elevatedBg)
          .borderRadius(RADIUS_PILL)
          .enabled(!this.working() && s.id !== this.activeId)
          .onClick(() => this.switchSubscription(s.id))
          .accessibilityText('切换到订阅 ' + s.name)
        Button('更新', { type: ButtonType.Capsule, stateEffect: true })
          .layoutWeight(1)
          .height(30)
          .fontSize(10)
          .fontColor(this.secondary())
          .backgroundColor(this.palette().elevatedBg)
          .borderRadius(RADIUS_PILL)
          .enabled(!this.working())
          .onClick(() => this.refreshSubscription(s.id))
          .accessibilityText('更新订阅 ' + s.name)
        Button('删除', { type: ButtonType.Capsule, stateEffect: true })
          .layoutWeight(1)
          .height(30)
          .fontSize(10)
          .fontColor(this.errorColor())
          .backgroundColor(this.dangerSoft())
          .borderRadius(RADIUS_PILL)
          .enabled(!this.working())
          .onClick(() => this.confirmRemove(s))
          .accessibilityText('删除订阅 ' + s.name)
      }
      .width('100%')
    }
    .width('100%')
    .padding(SPACE_MD)
    .backgroundColor(this.inputBg())
    .borderRadius(RADIUS_INPUT)
    .border({ width: 1, color: this.hairline() })
  }

  /** 订阅与智能页签：订阅管理 + 智能选路。 */
  @Builder
  private subscriptionsSection() {
    Column({ space: SPACE_MD }) {
      Row({ space: SPACE_SM }) {
        Column({ space: 2 }) {
          Text('订阅管理').fontSize(14).fontWeight(FontWeight.Medium).fontColor(this.primary())
          Text(this.activeName()).fontSize(10).fontColor(this.muted()).maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        Button(this.showSubscriptions ? '收起' : '管理', { type: ButtonType.Capsule, stateEffect: true })
          .height(30)
          .fontSize(11)
          .fontColor(this.secondary())
          .backgroundColor(this.inputBg())
          .borderRadius(RADIUS_PILL)
          .onClick(() => { this.showSubscriptions = !this.showSubscriptions; })
          .accessibilityText(this.showSubscriptions ? '收起订阅管理' : '展开订阅管理')
      }
      .width('100%')

      if (this.showSubscriptions) {
        if (this.subs.length === 0) {
          this.emptyHint('还没有订阅，粘贴链接添加一个')
        }
        ForEach(this.subs, (s: Subscription) => {
          this.subscriptionRow(s)
        }, (s: Subscription) => s.id)

        TextInput({ text: this.newUrl, placeholder: '粘贴订阅链接' })
          .width('100%')
          .fontSize(12)
          .height(42)
          .fontColor(this.primary())
          .placeholderColor(this.muted())
          .backgroundColor(this.inputBg())
          .borderRadius(RADIUS_INPUT)
          .border({ width: 1, color: this.hairline() })
          .onChange((value: string) => { this.newUrl = value; })

        Button(this.busy ? '正在处理…' : '添加并下载', { type: ButtonType.Capsule, stateEffect: true })
          .width('100%')
          .height(40)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor(this.accent())
          .borderRadius(RADIUS_PILL)
          .enabled(!this.working())
          .opacity(this.working() ? 0.6 : 1)
          .onClick(() => this.addSubscription())
          .accessibilityText('添加并下载订阅')

        if (this.importOpen) {
          this.importPanel()
        } else {
          this.moreButton('导入 YAML 文件内容', () => this.openImport())
        }
      }
    }
    .width('100%')
    .padding(SPACE_LG)
    .backgroundColor(this.cardBg())
    .borderRadius(RADIUS_CARD)
    .border({ width: 1, color: this.hairline() })
  }

  /** 导入 YAML：名称 + 多行内容 + 取消/导入。内联展开，不额外弹出全屏模态。 */
  @Builder
  private importPanel() {
    Column({ space: SPACE_SM }) {
      Row({ space: SPACE_SM }) {
        Text('导入 YAML').fontSize(12).fontWeight(FontWeight.Medium).fontColor(this.primary()).layoutWeight(1)
        Button('取消', { type: ButtonType.Capsule, stateEffect: true })
          .height(28)
          .fontSize(10)
          .fontColor(this.secondary())
          .backgroundColor(this.palette().elevatedBg)
          .borderRadius(RADIUS_PILL)
          .onClick(() => this.closeImport())
          .accessibilityText('取消导入 YAML')
      }
      .width('100%')

      TextInput({ text: this.importName, placeholder: '订阅名称（可留空）' })
        .width('100%')
        .height(38)
        .fontSize(12)
        .fontColor(this.primary())
        .placeholderColor(this.muted())
        .backgroundColor(this.palette().elevatedBg)
        .borderRadius(RADIUS_INPUT)
        .border({ width: 1, color: this.hairline() })
        .onChange((value: string) => { this.importName = value; })

      TextArea({ text: this.importYaml, placeholder: '粘贴 Clash / Mihomo YAML 内容（需包含 proxies 段）' })
        .width('100%')
        .height(140)
        .fontSize(11)
        .fontColor(this.primary())
        .placeholderColor(this.muted())
        .backgroundColor(this.palette().elevatedBg)
        .borderRadius(RADIUS_INPUT)
        .border({ width: 1, color: this.hairline() })
        .onChange((value: string) => { this.importYaml = value; })

      Button(this.busy ? '正在导入…' : '导入并启用', { type: ButtonType.Capsule, stateEffect: true })
        .width('100%')
        .height(38)
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(Color.White)
        .backgroundColor(this.accent())
        .borderRadius(RADIUS_PILL)
        .enabled(!this.working() && this.importYaml.trim().length > 0)
        .opacity(!this.working() && this.importYaml.trim().length > 0 ? 1 : 0.6)
        .onClick(() => this.submitImport())
        .accessibilityText('导入 YAML 并启用')
    }
    .width('100%')
    .padding(SPACE_MD)
    .backgroundColor(this.inputBg())
    .borderRadius(RADIUS_INPUT)
    .border({ width: 1, color: this.hairline() })
  }

  /** 诊断字段：标签 + 值（值过长时换行）。 */
  @Builder
  private diagRow(label: string, value: string) {
    Row({ space: SPACE_SM }) {
      Text(label).fontSize(11).fontColor(this.muted()).width(72)
      Text(value.length > 0 ? value : '—')
        .fontSize(11)
        .fontColor(this.primary())
        .layoutWeight(1)
        .maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .fontFeature('"tnum" 1')
    }
    .width('100%')
  }

  /**
   * 运行诊断卡片（可折叠）。
   *
   * 汇总 coreVersion / mode / routeName / currentExit / activeConnections / lastError，
   * 用于排查"显示已连接但网页打不开"。展开时才拉一次快照，收起后不占资源。
   */
  @Builder
  private diagnosticsSection() {
    Column({ space: SPACE_MD }) {
      Row({ space: SPACE_SM }) {
        Text('运行诊断').fontSize(14).fontWeight(FontWeight.Medium).fontColor(this.primary()).layoutWeight(1)
        Text(this.diagExpanded ? '收起' : '展开').fontSize(11).fontColor(this.secondary())
      }
      .width('100%')
      .onClick(() => this.toggleDiagnostics())
      .accessibilityText(this.diagExpanded ? '收起运行诊断' : '展开运行诊断')

      if (this.diagExpanded) {
        if (this.diagLoading && this.diag === null) {
          Text('正在收集诊断信息…').fontSize(11).fontColor(this.muted()).width('100%')
        } else if (this.diag !== null) {
          this.diagRow('内核版本', this.diag.coreVersion)
          this.diagRow('运行模式', this.modeLabel(this.diag.mode))
          this.diagRow('出口策略组', this.diag.routeName)
          this.diagRow('当前出口', this.diag.currentExit)
          this.diagRow('活动连接', this.diag.activeConnections.toString())
          this.diagRow('最近错误', this.diag.lastError)
          Button(this.diagLoading ? '刷新中…' : '刷新诊断', { type: ButtonType.Capsule, stateEffect: true })
            .width('100%')
            .height(34)
            .fontSize(11)
            .fontColor(this.accent())
            .backgroundColor(this.palette().accentSoft)
            .borderRadius(RADIUS_PILL)
            .enabled(!this.diagLoading)
            .onClick(() => this.refreshDiagnostics())
            .accessibilityText('刷新运行诊断')
        }
      }
    }
    .width('100%')
    .padding(SPACE_LG)
    .backgroundColor(this.cardBg())
    .borderRadius(RADIUS_CARD)
    .border({ width: 1, color: this.hairline() })
  }

  @Builder
  private smartSection() {
    Column({ space: SPACE_MD }) {
      this.smartHeader()
      if (this.showSmart) {
        this.settingRow('启动自动选路', this.autoSelectOnStart,
          (on: boolean) => { this.autoSelectOnStart = on; this.saveSetting('autoSelectOnStart', on); })
        this.settingRow('链路劣化自动切换', this.autoSwitchOnDegrade,
          (on: boolean) => { this.autoSwitchOnDegrade = on; this.saveSetting('autoSwitchOnDegrade', on); })
        this.settingRow('换节点后刷新网页', this.refreshAfterSwitch,
          (on: boolean) => { this.refreshAfterSwitch = on; this.saveSetting('refreshAfterSwitch', on); })
        this.settingRow('后台保持连接', this.keepAliveInBackground,
          (on: boolean) => { this.keepAliveInBackground = on; this.saveSetting('keepAliveInBackground', on); })
        Row({ space: SPACE_SM }) {
          Text('健康探测间隔').fontSize(12).fontColor(this.primary()).layoutWeight(1)
          Text(this.healthLabel).fontSize(11).fontColor(this.secondary())
        }
        .width('100%')
        Row({ space: 6 }) {
          this.intervalButton('30 秒', 30000)
          this.intervalButton('1 分钟', 60000)
          this.intervalButton('5 分钟', 300000)
          this.intervalButton('关闭', 0)
        }
        .width('100%')

        // 测速地址预设：影响单点测速 / 一键测速 / 启动选路的目标站点。
        Row({ space: SPACE_SM }) {
          Text('测速地址').fontSize(12).fontColor(this.primary()).layoutWeight(1)
          Text(this.testUrlLabel()).fontSize(11).fontColor(this.secondary()).maxLines(1)
        }
        .width('100%')
        Row({ space: 6 }) {
          ForEach(PROXY_TEST_PRESETS, (preset: ProxyTestPreset) => {
            this.testUrlChip(preset)
          }, (preset: ProxyTestPreset) => preset.url)
        }
        .width('100%')

        Button(this.autoTesting ? '正在测速…' : '立即测速并选最优',
          { type: ButtonType.Capsule, stateEffect: true })
          .width('100%')
          .height(40)
          .fontSize(12)
          .fontColor(this.accent())
          .backgroundColor(this.palette().accentSoft)
          .borderRadius(RADIUS_PILL)
          .enabled(!this.working() && !this.autoTesting && this.state === ProxyState.RUNNING)
          .opacity(!this.working() && !this.autoTesting && this.state === ProxyState.RUNNING ? 1 : 0.55)
          .onClick(() => this.runAutoTest())
          .accessibilityText('立即测速并选择最优节点')
        if (this.autoResult.length > 0) {
          Text(this.autoResult).fontSize(11).fontColor(this.secondary()).width('100%').maxLines(3)
        }
      }
    }
    .width('100%')
    .padding(SPACE_LG)
    .backgroundColor(this.cardBg())
    .borderRadius(RADIUS_CARD)
    .border({ width: 1, color: this.hairline() })
  }

  build() {
    // TopStart：320vp 的氛围光必须贴顶，Stack 默认 Center 会把它挪到屏幕中间。
    Stack({ alignContent: Alignment.TopStart }) {
      // 底层画布
      Column().width('100%').height('100%').backgroundColor(this.pageBg())
      // 顶部氛围光：随状态换色，不拦截触摸
      Column()
        .width('100%')
        .height(320)
        .radialGradient({
          center: ['50%', 0],
          radius: 360,
          colors: this.glowStops()
        })
        .hitTestBehavior(HitTestMode.None)

      Column() {
        this.headerBar()
        Scroll(this.scroller) {
          Column({ space: SPACE_MD }) {
            this.heroCard()
            this.modeSwitcher()
            if (this.errorText.length > 0) {
              this.errorBanner()
            }
            if (this.statusText.length > 0) {
              Text(this.statusText)
                .fontSize(11)
                .fontColor(this.accent())
                .width('100%')
                .padding({ left: 4 })
            }
            this.segmentedBar()
            if (this.section === 0) {
              this.nodesSection()
            } else {
              this.subscriptionsSection()
              this.smartSection()
              this.diagnosticsSection()
            }
            Blank().height(28)
          }
          .width('100%')
          .padding({ left: SPACE_LG, right: SPACE_LG, top: SPACE_SM })
        }
        .layoutWeight(1)
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
  }
}
