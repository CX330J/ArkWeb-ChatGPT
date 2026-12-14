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

function isDigitsOnly(value: string): boolean {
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

/** True only for HTTPS ChatGPT/OpenAI origins, including their subdomains. */
export function isTrustedChatGptOrigin(rawUrl: string): boolean {
  const trimmed: string = rawUrl.trim().toLowerCase();
  const scheme: string = 'https://';
  if (!trimmed.startsWith(scheme)) {
    return false;
  }
  let authority: string = trimmed.substring(scheme.length);
  const slash: number = authority.indexOf('/');
  if (slash >= 0) {
    authority = authority.substring(0, slash);
  }
  const query: number = authority.indexOf('?');
  if (query >= 0) {
    authority = authority.substring(0, query);
  }
  const hash: number = authority.indexOf('#');
  if (hash >= 0) {
    authority = authority.substring(0, hash);
  }
  if (authority.length === 0 || authority.indexOf('@') >= 0) {
    return false;
  }
  const portColon: number = authority.lastIndexOf(':');
  if (portColon >= 0) {
    const port: string = authority.substring(portColon + 1);
    if (!isDigitsOnly(port)) {
      return false;
    }
    authority = authority.substring(0, portColon);
  }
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
