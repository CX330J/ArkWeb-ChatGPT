/**
 * Shared first-party origin policy for ArkWeb permissions and the native
 * JavaScript bridge. Keep this parser deliberately small and strict: a page
 * is trusted only when its URL uses HTTPS and its hostname is chatgpt.com,
 * openai.com, or a real subdomain of either.
 */

export const TRUSTED_CHATGPT_BRIDGE_HOSTS: Array<string> = [
  'chatgpt.com',
  'www.chatgpt.com',
  '*.chatgpt.com',
  'openai.com',
  'www.openai.com',
  'auth.openai.com',
  '*.openai.com'
];

const WEB_SCHEMES: Array<string> = ['http:', 'https:', 'resource:', 'about:', 'blob:'];

/** Reject browser-normalized separators before inspecting the authority. */
export function strictHttpsHost(rawUrl: string): string {
  if (/[\\\s\x00-\x1f\x7f]/.test(rawUrl) || /%(?:0[0-9a-f]|1[0-9a-f]|5c|7f)/i.test(rawUrl)) {
    return '';
  }
  const match: RegExpMatchArray | null = rawUrl.match(/^https:\/\/([^/?#]+)/i);
  if (match === null) { return ''; }
  let host: string = match[1].toLowerCase();
  if (host.endsWith(':443')) { host = host.substring(0, host.length - 4); }
  if (host.length > 253 || !/^[a-z0-9.-]+$/.test(host)) { return ''; }
  const labels: Array<string> = host.split('.');
  for (let i: number = 0; i < labels.length; i++) {
    if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(labels[i])) { return ''; }
  }
  return host;
}

/** SSO redirects may leave first-party origins. This grants no bridge privileges. */
export function isAllowedWebViewNavigation(rawUrl: string): boolean {
  if (/[\\\x00-\x1f\x7f]/.test(rawUrl)) { return false; }
  const target: string = rawUrl.trim();
  if (/^https:/i.test(target)) { return strictHttpsHost(target).length > 0; }
  if (target.length === 0) { return true; } // Initial empty Web src / OAuth window.
  const colon: number = target.indexOf(':');
  return colon > 0 && WEB_SCHEMES.indexOf(target.substring(0, colon + 1).toLowerCase()) >= 0;
}

export const SCHEME_MAILTO: string = 'mailto:';
export const SCHEME_TEL: string = 'tel:';
export const SCHEME_SMS: string = 'sms:';
export const SCHEME_WEIXIN: string = 'weixin://';
export const SCHEME_QQ_LOGIN: string = 'https://xui.ptlogin2.qq.com/';
const EXTERNAL_PREFIXES: Array<string> = [SCHEME_MAILTO, 'tel://', SCHEME_TEL, SCHEME_SMS, SCHEME_WEIXIN, SCHEME_QQ_LOGIN];

/** Only the existing native handlers may take a main-frame request out of ArkWeb. */
export function externalNavigationPrefix(target: string): string {
  const head: string = target.substring(0, SCHEME_QQ_LOGIN.length).toLowerCase();
  for (let i = 0; i < EXTERNAL_PREFIXES.length; i++) {
    if (head.startsWith(EXTERNAL_PREFIXES[i])) { return EXTERNAL_PREFIXES[i]; }
  }
  return '';
}

/**
 * Return true only for a top-level URL that the WebView must not load.
 * Relative navigations are retained for normal in-page links; known native
 * hand-offs are retained for the existing mail/tel/sms/weixin/QQ routing.
 */
export function shouldBlockUnsafeTopLevelNavigation(rawUrl: string): boolean {
  if (/[\\\x00-\x1f\x7f]/.test(rawUrl)) { return true; }
  const target: string = rawUrl.trim();
  if (target.length === 0 || externalNavigationPrefix(target).length > 0) {
    return false;
  }
  // A URL without a scheme is relative to the current trusted document.
  if (target.indexOf(':') <= 0) {
    return false;
  }
  return !isAllowedWebViewNavigation(target);
}

/** True only for HTTPS ChatGPT/OpenAI origins, including their subdomains. */
export function isTrustedChatGptOrigin(rawUrl: string): boolean {
  const authority: string = strictHttpsHost(rawUrl);
  return authority === 'chatgpt.com' || authority.endsWith('.chatgpt.com') ||
    authority === 'openai.com' || authority.endsWith('.openai.com');
}

/** ArkWeb javaScriptProxy permission JSON for the first-party web hosts. */
export function buildChatGptBridgePermission(): string {
  let rules: string = '';
  for (let i = 0; i < TRUSTED_CHATGPT_BRIDGE_HOSTS.length; i++) {
    if (i > 0) {
      rules += ',';
    }
    rules += '{"scheme":"https","host":"' + TRUSTED_CHATGPT_BRIDGE_HOSTS[i] +
      '","port":"","path":""}';
  }
  return '{"javascriptProxyPermission":{"urlPermissionList":[' + rules + ']}}';
}
