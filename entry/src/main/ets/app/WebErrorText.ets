/**
 * WebErrorText.ets — the single redacted catch-summary helper for the web
 * layer (P2-07: one copy instead of five drifting duplicates).
 *
 * Web failures routinely embed sensitive payloads: signed image URLs, OAuth
 * authorization codes, picker file URIs, download source URLs with their
 * query tokens. None of those may reach the system log, so the summary is
 * limited to a numeric BusinessError code or the Error class name.
 *
 * Pure function, no @kit imports beyond the BusinessError type — safe to unit
 * test and to import from any web module.
 */
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * Redacted catch summary: BusinessError numeric code or Error name only.
 *
 * NEVER include `be.message` or JSON.stringify(err): the message can carry a
 * page URL, a signed image URL or an OAuth code (P2-APP-10).
 */
export function describeCatchError(err: Object): string {
  const be: BusinessError = err as BusinessError;
  if (typeof be.code === 'number') {
    return 'code=' + be.code.toString();
  }
  if (err instanceof Error) {
    return 'name=' + err.name;
  }
  return 'unknown';
}
