/**
 * 代理配置的持久化存储。
 *
 * 存什么：
 *   · 运行模式（rule / global / direct）
 *   · 智能选路相关开关与探测参数（测速地址、探测间隔）
 *   · 浮窗位置等界面偏好
 *   · 最近一次测速结果缓存（按订阅 id 分键）
 *
 * 为什么不存整份节点配置：
 *   节点配置每次从订阅拉取（订阅内容会变），存一份快照容易和订阅不一致。
 *   只持久化"用户的选择"，其余每次启动按需拉取。
 *
 * 存储选型：@ohos.data.preferences。
 * 理由：数据量小（几个字符串）、读写频繁（界面每次打开都要读）、
 * 用不着数据库；preferences 是键值对，最贴合。
 */

import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { PROXY_TEST_URL } from './ProxyConstants';

/**
 * mihomo 运行模式。
 *
 *   rule   —— 按订阅规则分流（默认，国内直连 / 国外走代理）
 *   global —— 所有流量走当前出口（排查节点可用性时最直观）
 *   direct —— 全部直连（等价于临时关闭代理，但内核仍在运行）
 *
 * 用字符串字面量联合而不是 enum：它同时是 mihomo 配置项 `mode` 的取值，
 * 也是 PATCH /configs 请求体的取值，字符串可以原样透传，不需要再转换。
 */
export type ProxyMode = 'rule' | 'global' | 'direct';

/** 持久化的代理设置。 */
export interface ProxySettings {
  /** 运行模式，默认 rule */
  proxyMode: ProxyMode;
  /** 启动时自动测速并选择最快节点 */
  autoSelectOnStart: boolean;
  /** 链路劣化时自动切换到更优节点 */
  autoSwitchOnDegrade: boolean;
  /** 后台保持代理链路（申请长时任务，避免回前台断网） */
  keepAliveInBackground: boolean;
  /** 自动换节点后是否刷新网页，让长连接走新出口 */
  refreshAfterSwitch: boolean;
  /** 健康探测间隔（毫秒），0 表示关闭 */
  healthCheckIntervalMs: number;
  /** 节点延迟测试地址；空串表示用默认 PROXY_TEST_URL */
  testUrl: string;
  /** 「智能选路」卡片是否展开（记忆用户上次的收起/展开状态） */
  smartPanelExpanded: boolean;
  /** 右侧代理浮窗距顶部的距离（vp） */
  fabTopVp: number;
  /**
   * 旧版全局测速缓存（JSON 字符串：{ at, entries:[{name,delay}] }）。
   *
   * 保留原因：设置面板（受保护文件）仍按这个字段读写。
   * 新版按订阅 id 分键存放（见 latencyCacheKey），这里只作为兼容回退。
   */
  latencyCache: string;
}

/** 把任意字符串收敛为合法模式；未知值一律回落到 rule。 */
export function normalizeProxyMode(value: string): ProxyMode {
  if (value === 'global') {
    return 'global';
  }
  if (value === 'direct') {
    return 'direct';
  }
  return 'rule';
}

const PREF_NAME: string = 'proxy_settings';
const KEY_PROXY_MODE: string = 'proxy_mode';
const KEY_AUTO_SELECT: string = 'auto_select_on_start';
const KEY_AUTO_SWITCH: string = 'auto_switch_on_degrade';
const KEY_KEEP_ALIVE: string = 'keep_alive_background';
const KEY_REFRESH_AFTER: string = 'refresh_after_switch';
const KEY_HEALTH_MS: string = 'health_check_interval_ms';
const KEY_TEST_URL: string = 'test_url';
const KEY_SMART_EXPANDED: string = 'smart_panel_expanded';
const KEY_FAB_TOP: string = 'fab_top_vp';
const KEY_LATENCY_CACHE: string = 'latency_cache';
const KEY_LATENCY_PREFIX: string = 'latency_cache_';

/** 按订阅 id 生成测速缓存的 preferences 键。 */
export function latencyCacheKey(subId: string): string {
  return buildLatencyCacheKey(subId);
}

/** 内部实现：模块函数与 ProxySettingsStore.latencyCacheKey 共用，避免两处规则漂移。 */
function buildLatencyCacheKey(subId: string): string {
  return KEY_LATENCY_PREFIX + (subId.length > 0 ? subId : 'default');
}

/** 默认值：未配置状态；自动选路默认开启，后台保活默认开启。 */
export function defaultProxySettings(): ProxySettings {
  return {
    proxyMode: 'rule',
    autoSelectOnStart: true,
    autoSwitchOnDegrade: true,
    keepAliveInBackground: true,
    refreshAfterSwitch: true,
    healthCheckIntervalMs: 60000,
    testUrl: PROXY_TEST_URL,
    smartPanelExpanded: true,
    fabTopVp: 150,
    latencyCache: ''
  };
}

/**
 * 代理设置的读写。
 *
 * 设计要点：所有方法都不抛异常，读失败返回默认值、写失败返回 false。
 * 这样界面不需要处处 try/catch，也不会因为存储异常导致整个设置页打不开。
 */
export class ProxySettingsStore {
  private static store: preferences.Preferences | null = null;
  /**
   * 最近一次读到/写入的设置快照。
   *
   * 用途：生命周期回调（onPageHide）是同步的，没法 await 一次读盘，
   * 而内存里的副本可能已经过期（用户刚在面板里改完还没触发页面重读）。
   * 所有写入都经过 save()，读写都更新这份快照，同步路径读它即可拿到最新值。
   */
  private static cachedSettings: ProxySettings | null = null;

  /** 同步读取最新已知设置；从未成功读过时返回 null。 */
  static cached(): ProxySettings | null {
    return ProxySettingsStore.cachedSettings;
  }

  /** 静态别名：订阅 id -> 测速缓存键，便于调用方从存储类直接取用。 */
  static latencyCacheKey(subId: string): string {
    return buildLatencyCacheKey(subId);
  }

  /** 初始化（幂等）。应用启动时调用一次即可。 */
  static async init(ctx: common.UIAbilityContext): Promise<void> {
    if (ProxySettingsStore.store !== null) {
      return;
    }
    try {
      ProxySettingsStore.store = await preferences.getPreferences(ctx, PREF_NAME);
    } catch (err) {
      console.error('ProxySettingsStore.init 失败: ' + JSON.stringify(err));
    }
  }

  /** 读取全部设置。 */
  static async load(): Promise<ProxySettings> {
    const s: ProxySettings = defaultProxySettings();
    const store = ProxySettingsStore.store;
    if (store === null) {
      return s;
    }
    try {
      s.proxyMode = normalizeProxyMode((await store.get(KEY_PROXY_MODE, 'rule')) as string);
      s.autoSelectOnStart = (await store.get(KEY_AUTO_SELECT, true)) as boolean;
      s.autoSwitchOnDegrade = (await store.get(KEY_AUTO_SWITCH, true)) as boolean;
      s.keepAliveInBackground = (await store.get(KEY_KEEP_ALIVE, true)) as boolean;
      s.refreshAfterSwitch = (await store.get(KEY_REFRESH_AFTER, true)) as boolean;
      s.healthCheckIntervalMs = (await store.get(KEY_HEALTH_MS, 60000)) as number;
      s.testUrl = (await store.get(KEY_TEST_URL, PROXY_TEST_URL)) as string;
      s.smartPanelExpanded = (await store.get(KEY_SMART_EXPANDED, true)) as boolean;
      s.fabTopVp = (await store.get(KEY_FAB_TOP, 150)) as number;
      s.latencyCache = (await store.get(KEY_LATENCY_CACHE, '')) as string;
      ProxySettingsStore.cachedSettings = s;
    } catch (err) {
      console.error('ProxySettingsStore.load 失败: ' + JSON.stringify(err));
    }
    return s;
  }

  /** 保存全部设置。 */
  static async save(s: ProxySettings): Promise<boolean> {
    const store = ProxySettingsStore.store;
    if (store === null) {
      return false;
    }
    try {
      await store.put(KEY_PROXY_MODE, s.proxyMode);
      await store.put(KEY_AUTO_SELECT, s.autoSelectOnStart);
      await store.put(KEY_AUTO_SWITCH, s.autoSwitchOnDegrade);
      await store.put(KEY_KEEP_ALIVE, s.keepAliveInBackground);
      await store.put(KEY_REFRESH_AFTER, s.refreshAfterSwitch);
      await store.put(KEY_HEALTH_MS, s.healthCheckIntervalMs);
      await store.put(KEY_TEST_URL, s.testUrl);
      await store.put(KEY_SMART_EXPANDED, s.smartPanelExpanded);
      await store.put(KEY_FAB_TOP, s.fabTopVp);
      await store.put(KEY_LATENCY_CACHE, s.latencyCache);
      await store.flush();
      // 写盘成功才更新快照：写失败时内存与磁盘不一致，宁可让同步路径读旧值。
      ProxySettingsStore.cachedSettings = s;
      return true;
    } catch (err) {
      console.error('ProxySettingsStore.save 失败: ' + JSON.stringify(err));
      return false;
    }
  }

  /**
   * 读取指定订阅的测速缓存。
   *
   * 迁移安全：旧版本把缓存写在全局键 latency_cache 上。分键值为空时回退读旧键，
   * 下一次写入（saveLatencyCache）会落到分键上，旧数据自然淘汰。
   */
  static async loadLatencyCache(subId: string): Promise<string> {
    const store = ProxySettingsStore.store;
    if (store === null) {
      return '';
    }
    try {
      const scoped: string = (await store.get(latencyCacheKey(subId), '')) as string;
      if (scoped.length > 0) {
        return scoped;
      }
      return (await store.get(KEY_LATENCY_CACHE, '')) as string;
    } catch (err) {
      return '';
    }
  }

  /**
   * 写入指定订阅的测速缓存。
   *
   * 同时更新全局键：设置面板（受保护文件）只认 settings.latencyCache，
   * 不同步的话面板打开后仍显示旧结果。两处写的是同一份 JSON，不会冲突。
   */
  static async saveLatencyCache(subId: string, json: string): Promise<boolean> {
    const store = ProxySettingsStore.store;
    if (store === null) {
      return false;
    }
    try {
      await store.put(latencyCacheKey(subId), json);
      await store.put(KEY_LATENCY_CACHE, json);
      await store.flush();
      const cached: ProxySettings | null = ProxySettingsStore.cachedSettings;
      if (cached !== null) {
        cached.latencyCache = json;
      }
      return true;
    } catch (err) {
      console.warn('ProxySettingsStore.saveLatencyCache 失败: ' + JSON.stringify(err));
      return false;
    }
  }

  /** 删除指定订阅的测速缓存（订阅被移除时调用，避免偏好设置里留下孤儿键）。 */
  static async clearLatencyCache(subId: string): Promise<void> {
    const store = ProxySettingsStore.store;
    if (store === null) {
      return;
    }
    try {
      await store.delete(latencyCacheKey(subId));
      await store.flush();
    } catch (err) {
      // 键不存在时 delete 可能报错：清理是尽力而为，不影响订阅删除本身。
      console.warn('ProxySettingsStore.clearLatencyCache 失败: ' + JSON.stringify(err));
    }
  }
}
