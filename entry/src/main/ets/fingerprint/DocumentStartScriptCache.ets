/**
 * Bounded cache for the composed ArkWeb document-start ScriptItem arrays.
 *
 * Fingerprint script strings are cached by FingerprintScriptBuilder. This
 * layer reuses the small arrays that join those scripts to the page's stable
 * enhancement scripts across warm Index remounts. One-shot storage restore
 * scripts are explicitly excluded because they contain session data.
 */

/** A tiny process-wide LRU keeps account switches warm without retaining an unbounded set. */
export const DOCUMENT_START_SCRIPT_CACHE_CAPACITY: number = 4;

interface DocumentStartScriptCacheEntry {
  profileId: string;
  fingerprintVersion: string;
  themeFlags: number;
  source: Array<ScriptItem>;
  defaults: Array<ScriptItem>;
  scripts: Array<ScriptItem>;
}

export interface DocumentStartScriptCacheStats {
  hits: number;
  misses: number;
  size: number;
}

let cacheEntries: Array<DocumentStartScriptCacheEntry> = [];
let cacheHits: number = 0;
let cacheMisses: number = 0;

/** Compare small immutable ScriptItem lists; never join or serialize the script bodies. */
function sameScriptItems(left: Array<ScriptItem>, right: Array<ScriptItem>): boolean {
  if (left === right) {
    return true;
  }
  if (left.length !== right.length) {
    return false;
  }
  for (let i = 0; i < left.length; i++) {
    const previous: ScriptItem = left[i];
    const next: ScriptItem = right[i];
    if (previous === next) {
      continue;
    }
    if (previous.script !== next.script || previous.urlRegexRules !== next.urlRegexRules ||
      previous.scriptRules.length !== next.scriptRules.length) {
      return false;
    }
    for (let j = 0; j < previous.scriptRules.length; j++) {
      if (previous.scriptRules[j] !== next.scriptRules[j]) {
        return false;
      }
    }
  }
  return true;
}

/** Build or reuse a composed script array. Non-cacheable one-shot payloads are never retained. */
export function getOrBuildDocumentStartScripts(profileId: string, fingerprintVersion: string,
  themeFlags: number, source: Array<ScriptItem>, defaults: Array<ScriptItem>,
  cacheable: boolean): Array<ScriptItem> {
  if (cacheable) {
    for (let i = 0; i < cacheEntries.length; i++) {
      const entry: DocumentStartScriptCacheEntry = cacheEntries[i];
      if (entry.profileId === profileId && entry.fingerprintVersion === fingerprintVersion &&
        entry.themeFlags === themeFlags) {
        if (sameScriptItems(entry.source, source) && sameScriptItems(entry.defaults, defaults)) {
          cacheHits++;
          if (i !== cacheEntries.length - 1) {
            cacheEntries.splice(i, 1);
            cacheEntries.push(entry);
          }
          return entry.scripts;
        } else {
          // Content/rules changed under the same revision: replace, never serve stale injection.
          cacheEntries.splice(i, 1);
          break;
        }
      }
    }
  }

  cacheMisses++;
  const scripts: Array<ScriptItem> = [];
  for (let i = 0; i < source.length; i++) {
    scripts.push(source[i]);
  }
  for (let i = 0; i < defaults.length; i++) {
    scripts.push(defaults[i]);
  }
  if (cacheable) {
    if (cacheEntries.length >= DOCUMENT_START_SCRIPT_CACHE_CAPACITY) {
      cacheEntries.splice(0, 1);
    }
    const entry: DocumentStartScriptCacheEntry = {
      profileId: profileId,
      fingerprintVersion: fingerprintVersion,
      themeFlags: themeFlags,
      source: source,
      defaults: defaults,
      scripts: scripts
    };
    cacheEntries.push(entry);
  }
  return scripts;
}

/** Drop rebuildable arrays after pressure or coordinator teardown. */
export function resetDocumentStartScriptCache(): void {
  cacheEntries = [];
  cacheHits = 0;
  cacheMisses = 0;
}

/** Counters expose no script contents and keep the cache easy to test. */
export function getDocumentStartScriptCacheStats(): DocumentStartScriptCacheStats {
  const stats: DocumentStartScriptCacheStats = {
    hits: cacheHits,
    misses: cacheMisses,
    size: cacheEntries.length
  };
  return stats;
}
