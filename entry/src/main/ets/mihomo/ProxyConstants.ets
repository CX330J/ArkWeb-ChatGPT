/**
 * 代理子系统的公共常量。
 *
 * 这里只放"多处共用、且不依赖任何运行时状态"的纯常量：
 *   · 测速目标与超时 / 并发
 *   · 本地内核的监听地址与 mixed 端口
 *   · 设置页可选的测速地址预设
 *
 * 不放在 ConfigBuilder 里：SubscriptionLoader（订阅拉取失败时经本地代理重试）
 * 也需要本地地址/端口，而 ConfigBuilder 依赖 SubscriptionLoader —— 反向 import
 * 会形成循环。常量文件没有依赖，谁都可以安全引用。
 */

/** 默认测速目标：返回 204 的空响应，体积最小、最能代表"能出网"。 */
export const PROXY_TEST_URL: string = 'https://www.gstatic.com/generate_204';
/** 单节点测速超时（毫秒）。 */
export const PROXY_TEST_TIMEOUT_MS: number = 4000;
/** 并发测速的 worker 数。 */
export const PROXY_TEST_CONCURRENCY: number = 8;

/** 本地内核监听地址：只绑回环，不对局域网暴露。 */
export const PROXY_LOCAL_HOST: string = '127.0.0.1';
/** mixed 端口（HTTP + SOCKS 共用），内核与 ArkWeb 代理覆盖都用它。 */
export const DEFAULT_MIXED_PORT: number = 7890;

/** 设置页可选的测速目标。 */
export interface ProxyTestPreset {
  /** 展示名 */
  label: string;
  /** 完整 URL */
  url: string;
}

/**
 * 测速地址预设。
 *
 * 为什么不止一个：
 *   · gstatic/cloudflare 的 204 只证明"能出网"，不证明"目标站点可达"；
 *   · ChatGPT 的 favicon 能额外验证目标域是否被节点地区屏蔽，
 *     排查"代理是通的但网页打不开"时更有针对性。
 * 默认仍是 gstatic：体积最小，对节点流量最友好。
 */
export const PROXY_TEST_PRESETS: ProxyTestPreset[] = [
  { label: 'Google 204', url: 'https://www.gstatic.com/generate_204' },
  { label: 'ChatGPT', url: 'https://chatgpt.com/favicon.ico' },
  { label: 'Cloudflare 204', url: 'https://cp.cloudflare.com/generate_204' }
];
