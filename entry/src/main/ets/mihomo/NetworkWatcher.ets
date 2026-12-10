/**
 * 系统网络变化监听。
 *
 * 要解决的问题：
 *   代理链路是"应用 → 本地内核 → 节点 → 目标"。切换 Wi-Fi/蜂窝、断网再恢复时，
 *   内核到节点的那段连接会全部失效，但应用侧状态仍然是 RUNNING ——
 *   页面表现为"一直转圈/请求失败"，而代理管理器和健康探测都要等到下一个周期
 *   （默认 60 秒，后台回来才立即）才会发现。
 *
 * 做法：
 *   订阅默认网络的 netAvailable / netLost，并补充 netCapabilitiesChange /
 *   netConnectionPropertiesChange。网络恢复或承载方式变化时通知调用方立刻做一次
 *   "内核探活 + 重新下发代理设置"，比等健康探测的下一轮快得多。
 *
 * 为什么不能只监听"可用/丢失"两种事件：
 *   Wi-Fi 与蜂窝之间切换、或从一个 Wi-Fi 换到另一个 Wi-Fi 时，系统可能只更新
 *   默认网络的属性/能力，不发 netLost —— 只监听可用/丢失会漏掉这类"路径换了但
 *   网络一直在线"的切换，表现就是切完 Wi-Fi 后网页持续失败到下一次健康探测。
 *
 * 去抖：
 *   netCapabilitiesChange 在切换时会连着触发多次，调用方（Index）也有 3 秒去抖；
 *   这里再加一层最小间隔，避免一次切换把恢复流程触发成串。
 */

import { connection } from '@kit.NetworkKit';

export type NetworkChangeListener = () => void;

/** 同一轮网络变化里最多通知一次的最小间隔。 */
const MIN_NOTIFY_INTERVAL_MS: number = 1500;

export class NetworkWatcher {
  private static netConnection: connection.NetConnection | null = null;
  private static listener: NetworkChangeListener | null = null;
  /**
   * 上一次已知的联网状态：只有"从断开变为恢复"才通知，避免重复恢复。
   *
   * 初值不能假定为 true。应用在断网状态下冷启动时，第一次 netAvailable 之前
   * 根本不会收到 netLost，若初值是 true，那么"网络真正恢复"的那一刻会被
   * 当成"本来就在线"而丢掉 —— 恰好是这个功能最该起作用的那一次。
   * 所以注册前先向系统查一次默认网络。
   */
  private static online: boolean = true;
  /** 上一次已知的默认网络 id 与承载类型，用于识别"没有 netLost 的换网"。 */
  private static lastNetId: number = 0;
  private static lastBearer: string = '';
  /** 是否已经用系统当前网络建立过基线；首次事件只记录不通知。 */
  private static hasBaseline: boolean = false;
  private static lastNotifyAt: number = 0;

  static isOnline(): boolean {
    return NetworkWatcher.online;
  }

  /**
   * 开始监听；重复调用只替换回调，不重复注册（系统侧的监听器会累积）。
   */
  static start(onAvailable: NetworkChangeListener): void {
    NetworkWatcher.listener = onAvailable;
    if (NetworkWatcher.netConnection !== null) {
      return;
    }
    // 用系统当前的真实状态做基线（id === 0 表示没有默认网络）。
    NetworkWatcher.online = NetworkWatcher.queryOnline();
    NetworkWatcher.hasBaseline = false;
    NetworkWatcher.lastNetId = 0;
    NetworkWatcher.lastBearer = '';
    NetworkWatcher.lastNotifyAt = 0;
    try {
      const net: connection.NetConnection = connection.createNetConnection();
      // 先落引用再注册：register 的回调是异步的，这段窗口里若又来一次 start()，
      // 靠这个引用挡住第二次 createNetConnection（否则会注册出两条连接）。
      NetworkWatcher.netConnection = net;
      net.on('netAvailable', (handle: connection.NetHandle) => {
        NetworkWatcher.handleNetworkUp(handle.netId, NetworkWatcher.lastBearer, false);
      });
      net.on('netLost', (handle: connection.NetHandle) => {
        NetworkWatcher.online = false;
      });
      // 承载方式变化（Wi-Fi <-> 蜂窝）：netLost 不一定触发，必须单独监听。
      net.on('netCapabilitiesChange', (info: connection.NetCapabilityInfo) => {
        NetworkWatcher.handleNetworkUp(info.netHandle.netId,
          NetworkWatcher.bearerKey(info.netCap), true);
      });
      // 连接属性变化（换 SSID、重新拨号等）：netId 可能不变，按"可能换了路径"处理。
      net.on('netConnectionPropertiesChange', (info: connection.NetConnectionPropertyInfo) => {
        NetworkWatcher.handleNetworkUp(info.netHandle.netId, NetworkWatcher.lastBearer, true);
      });
      // 注册失败必须回滚引用：留着它会让 start() 的幂等判断永久跳过重建，
      // 这个页面实例内就再也监听不到网络变化了。
      net.register((err: Object) => {
        if (!err) {
          return;
        }
        console.warn('NetworkWatcher: 注册失败 ' + JSON.stringify(err));
        if (NetworkWatcher.netConnection === net) {
          NetworkWatcher.netConnection = null;
        }
        try { net.unregister(() => {}); } catch (unregisterError) { /* 未注册成功，忽略 */ }
      });
    } catch (err) {
      // 没有 GET_NETWORK_INFO 权限或系统能力缺失时走到这里：退化为"不监听"。
      console.warn('NetworkWatcher: 初始化失败 ' + JSON.stringify(err));
      NetworkWatcher.netConnection = null;
    }
  }

  /**
   * 统一处理"网络在线"类事件。
   *
   * @param netId 当前默认网络 id
   * @param bearer 承载类型串（Wi-Fi / 蜂窝 / 以太网…）
   * @param pathMayChange 该事件是否可能意味着路径变了（能力/属性变化事件传 true）
   */
  private static handleNetworkUp(netId: number, bearer: string, pathMayChange: boolean): void {
    if (netId === 0) {
      // netId 0 表示没有默认网络：等价于离线。
      NetworkWatcher.online = false;
      return;
    }
    const wasOffline: boolean = !NetworkWatcher.online;
    const firstEvent: boolean = !NetworkWatcher.hasBaseline;
    // 承载类型未知时（首次事件 / 属性变化事件）不参与比较，避免空串被当成"变了"。
    const bearerChanged: boolean = NetworkWatcher.lastBearer.length > 0 && bearer.length > 0 &&
      bearer !== NetworkWatcher.lastBearer;
    const changed: boolean = !firstEvent &&
      (netId !== NetworkWatcher.lastNetId || bearerChanged);
    NetworkWatcher.online = true;
    NetworkWatcher.hasBaseline = true;
    NetworkWatcher.lastNetId = netId;
    if (bearer.length > 0) {
      NetworkWatcher.lastBearer = bearer;
    }
    // 首次事件只建立基线（注册时系统会立即回调一次当前网络），不触发恢复；
    // 之后"从断网恢复 / 网络 id 或承载方式变化 / 属性变化"都视为需要修复链路。
    if (wasOffline || changed || (pathMayChange && !firstEvent)) {
      NetworkWatcher.notify();
    }
  }

  /** 承载类型转成可比较的字符串；数组顺序不影响语义，排序后拼接。 */
  private static bearerKey(cap: connection.NetCapabilities): string {
    try {
      const types: connection.NetBearType[] = cap.bearerTypes;
      if (types === undefined || types.length === 0) {
        return '';
      }
      const parts: string[] = [];
      for (let i = 0; i < types.length; i++) {
        parts.push(types[i].toString());
      }
      parts.sort();
      return parts.join(',');
    } catch (err) {
      return '';
    }
  }

  /** 去抖后通知调用方；监听器异常不能影响系统事件的后续分发。 */
  private static notify(): void {
    const now: number = Date.now();
    if (now - NetworkWatcher.lastNotifyAt < MIN_NOTIFY_INTERVAL_MS) {
      return;
    }
    NetworkWatcher.lastNotifyAt = now;
    const listener: NetworkChangeListener | null = NetworkWatcher.listener;
    if (listener === null) {
      return;
    }
    try {
      listener();
    } catch (err) {
      console.error('NetworkWatcher: 回调异常 ' + JSON.stringify(err));
    }
  }

  /** 同步查询系统当前是否有默认网络；查询失败按"在线"处理，避免误报恢复。 */
  private static queryOnline(): boolean {
    try {
      const handle: connection.NetHandle = connection.getDefaultNetSync();
      return handle !== undefined && handle !== null && handle.netId !== 0;
    } catch (err) {
      return true;
    }
  }

  /** 停止监听并释放系统侧注册。 */
  static stop(): void {
    NetworkWatcher.listener = null;
    // 复位基线：下一个页面实例 start() 时会重新查询，不会继承这一轮的旧值。
    NetworkWatcher.online = true;
    NetworkWatcher.hasBaseline = false;
    NetworkWatcher.lastNetId = 0;
    NetworkWatcher.lastBearer = '';
    NetworkWatcher.lastNotifyAt = 0;
    const net: connection.NetConnection | null = NetworkWatcher.netConnection;
    if (net === null) {
      return;
    }
    NetworkWatcher.netConnection = null;
    try {
      net.unregister((err: Object) => {
        if (err) {
          console.warn('NetworkWatcher: 注销失败 ' + JSON.stringify(err));
        }
      });
    } catch (err) { /* 已注销或系统能力缺失：忽略 */ }
  }
}
