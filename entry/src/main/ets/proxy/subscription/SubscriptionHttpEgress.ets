import { http } from '@kit.NetworkKit';
import { WebEgressGate } from '../core/WebEgressGate';
import mihomoNative, { MihomoNativeApi } from 'libmihomo.so';
import { SubscriptionIntervalBox } from './SubscriptionHttpTypes';

/** Fetch subscription text only while the protected loopback route is stable. */
export async function httpGetText(url: string, intervalOut: SubscriptionIntervalBox,
  proxyRequired: boolean = true): Promise<string> {
  let generation: number = -1;
  let port: number = 0;
  if (proxyRequired) {
    if (!WebEgressGate.isOpen() || WebEgressGate.isWaitingForRoute()) {
      throw new Error('protected route unavailable');
    }
    generation = WebEgressGate.generation();
    const native: MihomoNativeApi = mihomoNative;
    port = native.webEgressPort();
    if (!Number.isInteger(port) || port < 1 || port > 65535) {
      throw new Error('protected route unavailable');
    }
  }
  const req = http.createHttp();
  try {
    const resp = await req.request(url, {
      method: http.RequestMethod.GET,
      header: {
        'User-Agent': 'clash-verge/v2.0.0',
        'Accept': 'text/yaml,application/yaml,*/*'
      },
      connectTimeout: 15000,
      readTimeout: 20000,
      expectDataType: http.HttpDataType.STRING,
      maxLimit: 8 * 1024 * 1024,
      usingProxy: proxyRequired ? { host: '127.0.0.1', port: port, exclusionList: [] } : false,
      maxRedirects: proxyRequired ? 0 : 5
    });
    if (proxyRequired && (WebEgressGate.generation() !== generation || !WebEgressGate.isOpen() ||
      WebEgressGate.isWaitingForRoute())) {
      throw new Error('protected route changed');
    }
    if (resp.responseCode !== 200) { throw new Error('HTTP ' + resp.responseCode.toString()); }
    intervalOut.hours = intervalFromHeaders(resp.header);
    const result: string | Object = resp.result;
    if (typeof result !== 'string') { throw new Error('invalid subscription response'); }
    if (utf8ByteLength(result) > 8 * 1024 * 1024) { throw new Error('subscription body exceeds the 8 MB limit'); }
    return result;
  } catch (err) {
    if (err instanceof Error && /^HTTP \d{3}$/.test(err.message)) { throw err; }
    throw new Error('http request failed');
  } finally {
    try { req.destroy(); } catch (err) { /* Ignore teardown errors. */ }
  }
}

function utf8ByteLength(value: string): number {
  let bytes: number = 0;
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code < 0x80) { bytes++; }
    else if (code < 0x800) { bytes += 2; }
    else if (code >= 0xD800 && code <= 0xDBFF) {
      if (i + 1 >= value.length || value.charCodeAt(i + 1) < 0xDC00 || value.charCodeAt(i + 1) > 0xDFFF) {
        return 8 * 1024 * 1024 + 1;
      }
      bytes += 4;
      i++;
    } else if (code >= 0xDC00 && code <= 0xDFFF) { return 8 * 1024 * 1024 + 1; }
    else { bytes += 3; }
    if (bytes > 8 * 1024 * 1024) { return bytes; }
  }
  return bytes;
}

function intervalFromHeaders(header: Object): number {
  if (header === undefined || header === null) { return 0; }
  const map: Record<string, string> = header as Record<string, string>;
  const keys: Array<string> = Object.keys(map);
  for (let i = 0; i < keys.length; i++) {
    if (keys[i].toLowerCase() === 'profile-update-interval') {
      const hours: number = Number(map[keys[i]]);
      return !isNaN(hours) && hours > 0 ? hours : 0;
    }
  }
  return 0;
}
