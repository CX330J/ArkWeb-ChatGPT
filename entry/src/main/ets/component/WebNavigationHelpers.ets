/** Small, allocation-free URL predicates used by the Web host hot paths. */
export function isHttpOrHttpsUrl(target: string): boolean {
  return target.startsWith('https://') || target.startsWith('http://');
}

/** Normalize an origin-only loadUrl target to the form reported by ArkWeb. */
export function canonicalHandoffUrl(target: string): string {
  const schemeEnd: number = target.indexOf('://');
  if (schemeEnd < 0) {
    return target;
  }
  let cursor: number = schemeEnd + 3;
  while (cursor < target.length) {
    const ch: string = target.charAt(cursor);
    if (ch === '/' || ch === '?' || ch === '#') {
      break;
    }
    cursor++;
  }
  if (cursor === target.length) {
    return target + '/';
  }
  if (target.charAt(cursor) === '/') {
    return target;
  }
  return target.substring(0, cursor) + '/' + target.substring(cursor);
}

/** Cheap first-character filter before the less common external-scheme table. */
export function mayBeExternalScheme(requestUrl: string): boolean {
  if (requestUrl.length < 5) {
    return false;
  }
  const first: string = requestUrl.charAt(0);
  return first === 'm' || first === 't' || first === 's' || first === 'w' || first === 'h';
}
