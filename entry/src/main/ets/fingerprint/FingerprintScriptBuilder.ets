/**
 * FingerprintScriptBuilder.ets — Phase 1B document-start fingerprint spoofing
 * script generator.
 *
 * Emits a self-contained, strict-mode-safe JavaScript IIFE that is injected
 * via `runJavaScriptOnDocumentStart` BEFORE any website script runs. The
 * profile config is embedded as safely escaped JSON (no template injection).
 *
 * Implemented spoofing surfaces (each gated by its profile toggle):
 *   1.  Seeded mulberry32 PRNG for deterministic per-account noise.
 *   2.  Navigator + userAgentData (mobile Android Chrome; locale/languages
 *       come from the per-profile config, so en-US / zh-CN / zh-TW all work).
 *   3.  Screen / viewport / DPR consistency.
 *   4.  US timezone + Intl + Date virtualization (DST aware for NY/LA/
 *       Chicago/Denver, none for Phoenix/Honolulu). EVERY local-time getter
 *       (getFullYear/getMonth/getDate/getDay/getHours/...) is virtualized and
 *       NaN-safe, so getHours() can never reveal the device wall clock; the
 *       local-time setters (setHours/setDate/setMonth/setFullYear/...) write
 *       in the same persona zone, so `setHours(0,0,0,0)` is persona midnight.
 *   5.  Canvas 2D + OffscreenCanvas deterministic ±1 LSB noise, bounded to
 *       a 64×64 probe window on the returned pixels or an export copy.
 *   6.  WebGL / WebGL2 vendor+renderer spoofing + readPixels noise.
 *   7.  AudioBuffer / AnalyserNode deterministic noise.
 *   8.  ClientRects deterministic sub-pixel noise (±0.0001 px). The
 *       per-profile offsets are computed ONCE at script init; the
 *       getBoundingClientRect/getClientRects hot paths (called thousands of
 *       times per second by virtualized chat lists) build one native DOMRect
 *       (JRect fallback) from precomputed offsets — no hashing, no
 *       defineProperty, no wrapper closures, no intermediate collections.
 *   9.  WebRTC IP-leak guard (relay-only, candidate + SDP filtering).
 *   10. Cross-iframe patch propagation via contentWindow/contentDocument.
 *
 * All patched functions carry `function ...() { [native code] }` masking so
 * `Function.prototype.toString` checks see them as native.
 */

import { MobileUsFingerprint, SecChBrandVersion } from '../contracts/ProfileContracts';

// ---------------------------------------------------------------------------
// Bounded LRU cache for generated document-start scripts
// ---------------------------------------------------------------------------

/**
 * The full spoofing bundle is ~25–30 KB of assembled JavaScript. A profile
 * switch, a fingerprint edit and every web-host remount call
 * `rebuildDocumentStartScripts()` for the SAME active profile; re-assembling
 * the identical string is pure wasted work on the cold-FCP critical path.
 *
 * The cache is keyed by a deterministic signature that covers EVERY field
 * reaching the emitted bytes (including the noise toggles and the derived
 * DST behaviour) plus `fingerprintHash`, so an edited/regenerated profile
 * always misses and rebuilds. Four entries keep the common "switch back and
 * forth between two accounts" flow warm without unbounded memory.
 */
export const FINGERPRINT_SCRIPT_CACHE_CAPACITY: number = 4;
/** Separator unlikely to appear in any fingerprint scalar (avoids collisions). */
const FP_CACHE_KEY_SEPARATOR: string = '\u0001';

let fpScriptCacheKeys: Array<string> = [];
let fpScriptCacheScripts: Array<string> = [];
let fpScriptCacheHits: number = 0;
let fpScriptCacheMisses: number = 0;

/** Cache counters for diagnostics and unit tests. */
export interface FingerprintScriptCacheStats {
  hits: number;
  misses: number;
  size: number;
}

/** Current cache counters (never exposes the scripts themselves). */
export function getFingerprintScriptCacheStats(): FingerprintScriptCacheStats {
  const stats: FingerprintScriptCacheStats = {
    hits: fpScriptCacheHits,
    misses: fpScriptCacheMisses,
    size: fpScriptCacheKeys.length
  };
  return stats;
}

/** Test hook: drop every cached script and reset the counters. */
export function resetFingerprintScriptCache(): void {
  fpScriptCacheKeys = [];
  fpScriptCacheScripts = [];
  fpScriptCacheHits = 0;
  fpScriptCacheMisses = 0;
}

/**
 * Deterministic cache key covering every spoofing field that reaches the
 * generated script, plus the fingerprint hash. Fields are concatenated in a
 * FIXED order (never object property order), so two equivalent fingerprints
 * constructed by different code paths share one cache entry.
 */
export function buildFingerprintScriptCacheKey(fp: MobileUsFingerprint): string {
  const brands: Array<string> = [];
  for (let i = 0; i < fp.brands.length; i++) {
    brands.push(fp.brands[i].brand + '|' + fp.brands[i].majorVersion
      + '|' + fp.brands[i].fullVersion);
  }
  const parts: Array<string> = [
    fp.fingerprintHash,
    fp.userAgent,
    brands.join(','),
    fp.isMobile ? '1' : '0',
    fp.deviceModel,
    fp.platform,
    fp.platformVersion,
    fp.chromeFullVersion,
    fp.maxTouchPoints.toString(),
    fp.hardwareConcurrency.toString(),
    fp.deviceMemory.toString(),
    fp.screenWidth.toString(),
    fp.screenHeight.toString(),
    fp.devicePixelRatio.toString(),
    fp.timezone,
    fp.timezoneOffsetMinutes.toString(),
    fp.locale,
    fp.languages.join(','),
    fp.seed.toString(),
    fp.canvasNoiseEnabled ? '1' : '0',
    fp.webglNoiseEnabled ? '1' : '0',
    fp.audioNoiseEnabled ? '1' : '0',
    fp.clientRectsNoiseEnabled ? '1' : '0',
    fp.webrtcProtectionEnabled ? '1' : '0',
    fp.hideWebViewArtifacts ? '1' : '0',
    fp.webglVendor,
    fp.webglRenderer
  ];
  return parts.join(FP_CACHE_KEY_SEPARATOR);
}

/**
 * Escapes a string for safe embedding inside a single-quoted JS literal.
 *
 * Besides quotes/backslashes/control characters, U+2028 LINE SEPARATOR and
 * U+2029 PARAGRAPH SEPARATOR are escaped: they are legal inside a JSON string
 * but act as line terminators in pre-ES2019 JavaScript source, so a raw one
 * would terminate the `JSON.parse('…')` literal the config is embedded in.
 * `JSON.stringify` leaves both characters unescaped, hence the explicit
 * code-point checks — they cover FingerprintScriptBuilder AND SessionIsolator,
 * which share this single escaping source of truth.
 */
export function escapeJsStringLiteral(raw: string): string {
  let out: string = '';
  for (let i = 0; i < raw.length; i++) {
    const ch: string = raw.charAt(i);
    const code: number = raw.charCodeAt(i);
    if (ch === '\\') {
      out = out + '\\\\';
    } else if (ch === '\'') {
      out = out + '\\\'';
    } else if (ch === '"') {
      out = out + '\\"';
    } else if (ch === '\n') {
      out = out + '\\n';
    } else if (ch === '\r') {
      out = out + '\\r';
    } else if (ch === '\t') {
      out = out + '\\t';
    } else if (ch === '<') {
      // Prevent '</script>' style breakout inside HTML embedding contexts.
      out = out + '\\u003C';
    } else if (ch === '>') {
      out = out + '\\u003E';
    } else if (code < 0x20 || code === 0x2028 || code === 0x2029) {
      let hex: string = code.toString(16);
      while (hex.length < 4) {
        hex = '0' + hex;
      }
      out = out + '\\u' + hex;
    } else {
      out = out + ch;
    }
  }
  return out;
}

/** Converts a brand list into a safe JS array literal of {brand,version}. */
function jsBrandsLiteral(brands: Array<SecChBrandVersion>): string {
  let out: string = '[';
  for (let i = 0; i < brands.length; i++) {
    if (i > 0) {
      out = out + ',';
    }
    out = out + '{brand:\'' + escapeJsStringLiteral(brands[i].brand)
      + '\',version:\'' + escapeJsStringLiteral(brands[i].majorVersion) + '\'}';
  }
  out = out + ']';
  return out;
}

/** Converts a full brand list into a safe JS array literal of {brand,version}. */
function jsFullBrandsLiteral(brands: Array<SecChBrandVersion>): string {
  let out: string = '[';
  for (let i = 0; i < brands.length; i++) {
    if (i > 0) {
      out = out + ',';
    }
    out = out + '{brand:\'' + escapeJsStringLiteral(brands[i].brand)
      + '\',version:\'' + escapeJsStringLiteral(brands[i].fullVersion) + '\'}';
  }
  out = out + ']';
  return out;
}

/**
 * Deterministic ±1 hash noise shared by the canvas / WebGL / client-rect
 * patches. Hoisted to IIFE scope (once) instead of being redeclared inside
 * the canvas block, so rect and readPixels noise work even when canvas noise
 * is disabled — and so the rect hot path never hashes per call.
 */
function buildNoiseForJs(): string {
  return 'function noiseFor(seed,x,y,idx){'
    + 'var h=mimul(x,374761393)^mimul(y,668265263)^mimul(idx,2246822519)^seed;'
    + 'h=mimul(h^(h>>>13),1274126177);'
    + 'return ((h^(h>>>16))&1)*2-1;'
    + '}';
}

/**
 * US DST rules: 2nd Sunday of March 2:00 local → 1st Sunday of November.
 *
 * The transition instants are cached per calendar year as UTC millisecond
 * bounds, so the hot `tzOffsetFor()` path is four numeric comparisons and
 * never allocates a Date. One cached year is enough: real browsing asks
 * about "now" thousands of times between rare year changes, and a cache
 * miss costs no more than the old per-call arithmetic.
 *
 * Weekday arithmetic deliberately uses the captured NATIVE Date/UTC getters
 * (`NativeGetUTCDay`/`NativeDateUTC`). The local-time getters are patched
 * below and the page may patch anything after us, so internal calendar math
 * must never re-enter the spoofed Date. Using `new Date(y,m,1).getDay()`
 * here would read the spoofed calendar and could shift the transition day.
 */
function buildUsDstTableJs(): string {
  return 'var __dstWinStart=0,__dstWinEnd=0,__dstStart=0,__dstEnd=0,__dstReady=false;'
    + 'function __dstBoundsFor(year){'
    + 'var dowMar1=NativeGetUTCDay.call(new NativeDate(NativeDateUTC(year,2,1)));'
    + 'var secondSun=8+((7-dowMar1)%7);'
    + 'var dowNov1=NativeGetUTCDay.call(new NativeDate(NativeDateUTC(year,10,1)));'
    + 'var firstSun=1+((7-dowNov1)%7);'
    // 02:00 LOCAL on the transition day, expressed in UTC: start is 02:00
    // standard (UTC = local + TZ_OFF), end is 02:00 daylight
    // (UTC = local + TZ_OFF - 60). Hardcoding 07:00/06:00 would only be
    // correct for Eastern; Chicago/Denver/LA/Anchorage shift by their offset.
    + '__dstStart=NativeDateUTC(year,2,secondSun,2,0,0)+TZ_OFF*60000;'
    + '__dstEnd=NativeDateUTC(year,10,firstSun,2,0,0)+(TZ_OFF-60)*60000;'
    + '__dstWinStart=NativeDateUTC(year,0,1,0,0,0);'
    + '__dstWinEnd=NativeDateUTC(year+1,0,1,0,0,0);'
    // The representable Date range starts/ends mid-year (April -271821,
    // September 275760), so the first/last year's boundaries overflow to
    // NaN. Clamp them to ±Infinity: the partial year keeps the same
    // March-start / November-end rule the old per-call implementation used.
    + 'if(__dstStart!==__dstStart){__dstStart=-Infinity;}'
    + 'if(__dstEnd!==__dstEnd){__dstEnd=Infinity;}'
    + 'if(__dstWinStart!==__dstWinStart){__dstWinStart=-Infinity;}'
    + 'if(__dstWinEnd!==__dstWinEnd){__dstWinEnd=Infinity;}'
    + '__dstReady=true;'
    + '}';
}

/**
 * Builds (or returns the cached) complete document-start spoofing script for
 * one profile. The returned string is plain ES5-compatible JavaScript, safe
 * to inject with `runJavaScriptOnDocumentStart`.
 *
 * A cache hit is O(entries) on a 4-item array (~0.01 ms) instead of a full
 * ~25–30 KB string assembly. The LRU touch keeps the active profile hot when
 * the user alternates between accounts.
 */
export function buildFingerprintDocumentStartScript(fp: MobileUsFingerprint): string {
  const key: string = buildFingerprintScriptCacheKey(fp);
  const cachedIndex: number = fpScriptCacheKeys.indexOf(key);
  if (cachedIndex >= 0) {
    fpScriptCacheHits++;
    const cachedScript: string = fpScriptCacheScripts[cachedIndex];
    // LRU touch: move the hit to the tail so eviction drops the coldest entry.
    if (cachedIndex !== fpScriptCacheKeys.length - 1) {
      fpScriptCacheKeys.splice(cachedIndex, 1);
      fpScriptCacheScripts.splice(cachedIndex, 1);
      fpScriptCacheKeys.push(key);
      fpScriptCacheScripts.push(cachedScript);
    }
    return cachedScript;
  }
  fpScriptCacheMisses++;
  const built: string = buildFingerprintDocumentStartScriptUncached(fp);
  if (fpScriptCacheKeys.length >= FINGERPRINT_SCRIPT_CACHE_CAPACITY) {
    fpScriptCacheKeys.splice(0, 1);
    fpScriptCacheScripts.splice(0, 1);
  }
  fpScriptCacheKeys.push(key);
  fpScriptCacheScripts.push(built);
  return built;
}

/** Uncached script assembly (the single source of truth for emitted bytes). */
function buildFingerprintDocumentStartScriptUncached(fp: MobileUsFingerprint): string {
  const cfg: string = escapeJsStringLiteral(JSON.stringify({
    ua: fp.userAgent,
    mobile: fp.isMobile,
    model: fp.deviceModel,
    platformVersion: fp.platformVersion,
    uaFullVersion: fp.chromeFullVersion,
    maxTouchPoints: fp.maxTouchPoints,
    hardwareConcurrency: fp.hardwareConcurrency,
    deviceMemory: fp.deviceMemory,
    screenWidth: fp.screenWidth,
    screenHeight: fp.screenHeight,
    devicePixelRatio: fp.devicePixelRatio,
    timezone: fp.timezone,
    timezoneOffsetMinutes: fp.timezoneOffsetMinutes,
    locale: fp.locale,
    languages: fp.languages,
    seed: fp.seed,
    hideWebViewArtifacts: fp.hideWebViewArtifacts,
    webglVendor: fp.webglVendor,
    webglRenderer: fp.webglRenderer,
    observesDst: fp.timezone === 'America/New_York'
      || fp.timezone === 'America/Chicago'
      || fp.timezone === 'America/Denver'
      || fp.timezone === 'America/Los_Angeles'
      || fp.timezone === 'America/Anchorage'
  }));

  const js: string = ''
    // ===== header + config =====
    + '(function(){'
    + '"use strict";'
    + 'if(typeof window==="undefined"||!window){return;}'
    + 'try{'
    + 'var G=window;'
    + 'var GUARD=Symbol("__museFpApplied");'
    + 'if(G[GUARD]===true){return;}'
    + 'Object.defineProperty(G,GUARD,{value:true,enumerable:false,configurable:false,writable:false});'
    + 'var CFG=JSON.parse(\'' + cfg + '\');'
    // Native Date handles captured BEFORE any patch. Every internal calendar
    // computation (DST bounds, dateParts) uses these, so it can neither
    // re-enter the patched Date constructor nor depend on page-patched
    // prototype getters — and the hot path allocates no Date at all.
    // NativeGetTime is the internal-slot reader for every patched prototype
    // method: `this.getTime()` would walk the (page-patchable) prototype on
    // every call, while the captured native getTime is a direct slot read and
    // matches what native getHours()/toString() would do on a subclass.
    + 'var NativeDate=Date;'
    + 'var NativeDateUTC=NativeDate.UTC;'
    + 'var NativeGetTime=NativeDate.prototype.getTime;'
    + 'var NativeSetTime=NativeDate.prototype.setTime;'
    + 'var NativeGetUTCFullYear=NativeDate.prototype.getUTCFullYear;'
    + 'var NativeGetUTCDay=NativeDate.prototype.getUTCDay;'
    // Closure-captured Math intrinsics: the per-pixel / per-rect / per-date
    // hot loops then do a local load instead of a global property lookup.
    + 'var mfloor=Math.floor,mimul=Math.imul,mmin=Math.min,mmax=Math.max,mabs=Math.abs;'

    // ===== native-code toString masking =====
    + 'var NATIVE_TOSTRING=Function.prototype.toString;'
    + 'var PATCHED=new WeakSet();'
    + 'function markNative(fn){if(typeof fn==="function"){PATCHED.add(fn);}return fn;}'
    + 'try{'
    + 'Function.prototype.toString=function toString(){'
    + 'try{if(PATCHED.has(this)){return "function "+(this.name||"")+"() { [native code] }";}}catch(_e){}'
    + 'return NATIVE_TOSTRING.call(this);'
    + '};'
    + 'markNative(Function.prototype.toString);'
    + '}catch(_e){}'

    // ===== seeded PRNG (mulberry32) =====
    + 'var SEED=(CFG.seed>>>0)||1;'
    + 'function mulberry32(a){'
    + 'return function(){'
    + 'a|=0;a=(a+0x6D2B79F5)|0;'
    + 'var t=mimul(a^(a>>>15),1|a);'
    + 't=(t+mimul(t^(t>>>7),61|t))^t;'
    + 'return ((t^(t>>>14))>>>0)/4294967296;'
    + '};}'
    + 'var prng=mulberry32(SEED);'

    // ===== shared deterministic noise (canvas / webgl / rects) =====
    + ((fp.canvasNoiseEnabled || fp.webglNoiseEnabled || fp.clientRectsNoiseEnabled)
      ? buildNoiseForJs() : '')

    // ===== defineProperty helper =====
    + 'function def(obj,prop,value){'
    + 'try{Object.defineProperty(obj,prop,{value:value,writable:true,enumerable:true,configurable:true});}'
    + 'catch(_e){try{obj[prop]=value;}catch(_e2){}}}'
    + 'function defHidden(obj,prop,value){'
    + 'try{Object.defineProperty(obj,prop,{value:value,writable:true,enumerable:false,configurable:true});}'
    + 'catch(_e){try{obj[prop]=value;}catch(_e2){}}}'
    // Copies every static own property of a NATIVE constructor onto its
    // wrapper with the ORIGINAL descriptor. Replacing a constructor must never
    // drop a static: `Intl.DateTimeFormat.supportedLocalesOf` is feature-
    // detected and CALLED by auth.openai.com's runtime (its absence was the
    // login white screen), `Date.now/UTC/parse` and
    // `RTCPeerConnection.generateCertificate` are the other known ones.
    // Standard Function props are skipped: `name`/`prototype` are set by the
    // wrapper itself, `length`/`caller`/`arguments` are not spoofing surfaces.
    // A plain `Patched.x = Orig.x` would also work but makes the static
    // ENUMERABLE, while native statics are non-enumerable — an easy tell.
    + 'function copyStatics(Orig,Patched){'
    + 'try{'
    + 'var names=Object.getOwnPropertyNames(Orig);'
    + 'for(var i=0;i<names.length;i++){'
    + 'var n=names[i];'
    + 'if(n==="length"||n==="name"||n==="prototype"||n==="arguments"||n==="caller"){continue;}'
    + 'if(Object.prototype.hasOwnProperty.call(Patched,n)){continue;}'
    + 'var d=Object.getOwnPropertyDescriptor(Orig,n);'
    + 'if(!d){continue;}'
    + 'try{Object.defineProperty(Patched,n,d);}catch(_e){}'
    + '}'
    + '}catch(_e){}'
    + '}'

    // ===== 2. navigator & userAgentData =====
    + 'var NAV=window.navigator;'
    + 'if(NAV){'
    + 'try{Object.defineProperty(window,"navigator",{value:NAV,configurable:true,enumerable:true,writable:false});}catch(_e){}'
    + 'def(NAV,"userAgent",CFG.ua);'
    + 'def(NAV,"appVersion",CFG.ua.substring(CFG.ua.indexOf("/")+1));'
    + 'def(NAV,"platform","Linux armv8l");'
    + 'def(NAV,"vendor","Google Inc.");'
    + 'def(NAV,"vendorSub","");'
    + 'def(NAV,"product","Gecko");'
    + 'def(NAV,"productSub","20030107");'
    + 'def(NAV,"language",CFG.locale);'
    + 'def(NAV,"languages",Object.freeze(CFG.languages));'
    + 'def(NAV,"maxTouchPoints",CFG.maxTouchPoints);'
    + 'def(NAV,"hardwareConcurrency",CFG.hardwareConcurrency);'
    + 'def(NAV,"deviceMemory",CFG.deviceMemory);'
    + 'def(NAV,"webdriver",false);'
    + 'if(CFG.hideWebViewArtifacts){'
    + 'if(!window.chrome){def(window,"chrome",{});}'
    + 'if(window.chrome){'
    + 'if(!window.chrome.runtime){def(window.chrome,"runtime",{});}'
    + 'if(!window.chrome.app){def(window.chrome,"app",{isInstalled:false,InstallState:{DISABLED:"disabled",INSTALLED:"installed",NOT_INSTALLED:"not_installed"},RunningState:{CANNOT_RUN:"cannot_run",READY_TO_RUN:"ready_to_run",RUNNING:"running"}});}}}'
    + 'var BRANDS=' + jsBrandsLiteral(fp.brands) + ';'
    + 'var FULL_BRANDS=' + jsFullBrandsLiteral(fp.brands) + ';'
    + 'var UAD={'
    + 'brands:BRANDS,'
    + 'mobile:true===CFG.mobile,'
    + 'platform:"Android",'
    + 'toJSON:function(){return{brands:BRANDS,mobile:true===CFG.mobile,platform:"Android"};}'
    + '};'
    + 'UAD.getHighEntropyValues=function(hints){'
    + 'return Promise.resolve({'
    + 'architecture:"",bitness:"",brands:BRANDS,fullVersionList:FULL_BRANDS,'
    + 'mobile:true===CFG.mobile,model:CFG.model,platform:"Android",'
    + 'platformVersion:CFG.platformVersion,uaFullVersion:CFG.uaFullVersion,'
    + 'wow64:false,formFactors:["Mobile"]'
    + '});'
    + '};'
    + 'try{Object.defineProperty(NAV,"userAgentData",{value:UAD,configurable:true,enumerable:true,writable:false});}catch(_e){def(NAV,"userAgentData",UAD);}'
    + '}'

    // ===== 3. screen & viewport =====
    + 'try{'
    + 'var SCR=window.screen;'
    + 'if(SCR){'
    + 'def(SCR,"width",CFG.screenWidth);'
    + 'def(SCR,"height",CFG.screenHeight);'
    + 'def(SCR,"availWidth",CFG.screenWidth);'
    + 'def(SCR,"availHeight",CFG.screenHeight);'
    + 'def(SCR,"colorDepth",24);'
    + 'def(SCR,"pixelDepth",24);}'
    + 'def(window,"devicePixelRatio",CFG.devicePixelRatio);'
    + '}catch(_e){}'

    // ===== 4. US timezone & Intl & Date =====
    + 'var TZ=CFG.timezone;'
    + 'var TZ_OFF=CFG.timezoneOffsetMinutes;'
    + 'var OBS_DST=true===CFG.observesDst;'
    + buildUsDstTableJs()
    + 'function tzOffsetFor(utcMs){'
    + 'if(!OBS_DST){return TZ_OFF;}'
    + 'if(!__dstReady||utcMs<__dstWinStart||utcMs>=__dstWinEnd){'
    + 'var y=NativeGetUTCFullYear.call(new NativeDate(utcMs));'
    + 'if(!isFinite(y)){return TZ_OFF;}'
    + '__dstBoundsFor(y);'
    + '}'
    + 'return (utcMs>=__dstStart&&utcMs<__dstEnd)?TZ_OFF-60:TZ_OFF;'
    + '}'
    + 'function fmtOffset(minutes){'
    + 'var sign=minutes>=0?"-":"+";'
    + 'var abs=mabs(minutes);'
    + 'var h=mfloor(abs/60);'
    + 'var m=abs%60;'
    + 'return "GMT"+sign+(h<10?"0":"")+h+(m<10?"0":"")+m;'
    + '}'
    + 'var TZ_NAMES={'
    + '"America/New_York":["Eastern Standard Time","Eastern Daylight Time"],'
    + '"America/Chicago":["Central Standard Time","Central Daylight Time"],'
    + '"America/Denver":["Mountain Standard Time","Mountain Daylight Time"],'
    + '"America/Phoenix":["Mountain Standard Time","Mountain Standard Time"],'
    + '"America/Los_Angeles":["Pacific Standard Time","Pacific Daylight Time"],'
    + '"America/Anchorage":["Alaska Standard Time","Alaska Daylight Time"],'
    + '"Pacific/Honolulu":["Hawaii-Aleutian Standard Time","Hawaii-Aleutian Standard Time"],'
    + '"Asia/Shanghai":["China Standard Time","China Standard Time"],'
    + '"Asia/Hong_Kong":["Hong Kong Standard Time","Hong Kong Standard Time"],'
    + '"Asia/Taipei":["Taipei Standard Time","Taipei Standard Time"]'
    + '};'
    + 'var TZ_PAIR=TZ_NAMES[TZ]||["Eastern Standard Time","Eastern Daylight Time"];'
    // Pure O(1) name lookup from the offset dateParts already computed.
    + 'function tzNameOf(off){return off===TZ_OFF?TZ_PAIR[0]:TZ_PAIR[1];}'
    // 4a. Intl virtualization
    // Construction is allocation-lean: no per-call slice/concat/bind.apply,
    // and resolvedOptions is a ONE-TIME prototype patch (native formatters
    // keep it on the prototype, never as an own property). The PUBLIC
    // constructor still returns a fresh formatter every time — cached
    // identity (`new DTF() === new DTF()`) would be trivially detectable.
    + 'try{'
    + 'var OrigDTF=Intl.DateTimeFormat;'
    + 'var locale=CFG.locale||"en-US";'
    // P2-10: capture the engine's REAL default timezone ONCE at install time.
    // It is the only trustworthy "the caller passed no timeZone" signal: a
    // formatter built with an explicit zone resolves to that zone, a bare one
    // resolves to the host default.
    + 'var __hostTz="";'
    + 'try{__hostTz=(OrigDTF.prototype&&OrigDTF.prototype.resolvedOptions)?OrigDTF.prototype.resolvedOptions.call(new OrigDTF()).timeZone:"";}catch(_e){}'
    + 'if(OrigDTF.prototype){'
    + 'var origDTFRO=OrigDTF.prototype.resolvedOptions;'
    // Only overwrite the resolved zone when the caller did NOT pass an explicit
    // timeZone (P2-10). A native formatter resolves to the host default when
    // no zone was requested; an explicit `{ timeZone: 'America/Chicago' }`
    // resolves to that zone and MUST survive verbatim.
    + 'var patchedDTFRO=function resolvedOptions(){var r=origDTFRO?origDTFRO.call(this):{};r.locale=locale;if(r.timeZone===undefined||r.timeZone===__hostTz||r.timeZone===TZ){r.timeZone=TZ;}return r;};'
    + 'markNative(patchedDTFRO);'
    + 'try{Object.defineProperty(OrigDTF.prototype,"resolvedOptions",{value:patchedDTFRO,writable:true,enumerable:false,configurable:true});}'
    + 'catch(_e){OrigDTF.prototype.resolvedOptions=patchedDTFRO;}'
    + '}'
    // Every option DateTimeFormat reads, in a fixed order (used by both the
    // faithful options clone and the formatter-cache key).
    + 'var DTF_OPT_NAMES=["localeMatcher","calendar","numberingSystem","hour12","hourCycle","timeZone","weekday","era","year","month","day","dayPeriod","hour","minute","second","fractionalSecondDigits","timeZoneName","dateStyle","timeStyle","formatMatcher"];'
    + 'function PatchedDTF(locales,options){'
    + 'var l=locales,o=options;'
    + 'if(arguments.length===0||l===undefined||l===null){l=locale;}'
    + 'else if(Object.prototype.toString.call(l)==="[object Array]"&&l.length===0){l=locale;}'
    // Clone the caller's options instead of mutating them: a page could
    // otherwise observe `options.timeZone` appearing after construction.
    // Reading every known option with Get (not just own enumerable keys)
    // matches how the native formatter consumes the object.
    + 'if(o&&typeof o==="object"){'
    // Null prototype: copying an option can never trigger a page-defined
    // setter inherited from Object.prototype.
    + 'var oc=Object.create(null);'
    + 'for(var oi=0;oi<DTF_OPT_NAMES.length;oi++){var ov=o[DTF_OPT_NAMES[oi]];if(ov!==undefined){oc[DTF_OPT_NAMES[oi]]=ov;}}'
    + 'o=oc;if(!o.timeZone){o.timeZone=TZ;}'
    + '}else{o={timeZone:TZ};}'
    // Called as a function this also returns a real formatter (native
    // semantics); the old bind.apply path returned a bound constructor.
    + 'return OrigDTF(l,o);'
    + '}'
    + 'PatchedDTF.prototype=OrigDTF.prototype;'
    // P0-APP-4/P1-APP-7: the shared prototype must not expose the native
    // formatter through `.constructor`, or a page can recover the real
    // device timezone via `new (Intl.DateTimeFormat.prototype.constructor)()`.
    + 'try{Object.defineProperty(PatchedDTF.prototype,"constructor",{value:PatchedDTF,writable:true,configurable:true});}catch(_e){}'
    + 'markNative(PatchedDTF);'
    + 'try{Object.defineProperty(PatchedDTF,"name",{value:"DateTimeFormat",enumerable:false});}catch(_e){}'
    // P0 LOGIN-WHITE-SCREEN FIX: the native constructor exposes the static
    // `supportedLocalesOf`, and auth.openai.com's app-runtime CALLS it
    // (`Intl.DateTimeFormat.supportedLocalesOf(...)`). The previous wrapper
    // dropped every static, so that call threw "TypeError:
    // Intl.DateTimeFormat.supportedLocalesOf is not a function" and the login
    // page never rendered. Re-attach a delegating wrapper (arguments are
    // forwarded verbatim; `this` is the ORIGINAL constructor, matching native
    // static-method semantics), mark it native for toString() parity, and use
    // the native descriptor shape: writable, non-enumerable, configurable.
    + 'try{'
    + 'if(typeof OrigDTF.supportedLocalesOf==="function"){'
    + 'var patchedSupportedLocalesOf=function supportedLocalesOf(locales){return OrigDTF.supportedLocalesOf.apply(OrigDTF,arguments);};'
    + 'markNative(patchedSupportedLocalesOf);'
    + 'try{Object.defineProperty(PatchedDTF,"supportedLocalesOf",{value:patchedSupportedLocalesOf,writable:true,enumerable:false,configurable:true});}'
    + 'catch(_e){PatchedDTF.supportedLocalesOf=patchedSupportedLocalesOf;}'
    + '}'
    // Safety net: preserve any other engine-provided static as-is.
    + 'copyStatics(OrigDTF,PatchedDTF);'
    + '}catch(_e){}'
    // Intl's constructor slots are non-enumerable; `def` would expose
    // DateTimeFormat through Object.keys(Intl).
    + 'defHidden(Intl,"DateTimeFormat",PatchedDTF);'
    // Bounded LRU (cap 32) of configured formatters for the Date.toLocale*
    // hot path: a long browsing session re-formats with the same handful of
    // option shapes thousands of times per second, and constructing a
    // formatter per call is the single most expensive Intl operation.
    // Internal reuse is unobservable (only the output string escapes); the
    // public constructor above stays identity-fresh.
    + 'var FMT_KEYS=[],FMT_VALS=[],FMT_CAP=32;'
    + 'var fmtFor=function(l,o){'
    + 'var key;'
    + 'if(l===undefined||l===null){key="~";}'
    + 'else if(Object.prototype.toString.call(l)==="[object Array]"){key="A"+l.join("\\u0002");}'
    + 'else{key="L"+String(l);}'
    // Fixed option-name order: no for-in, no key array, no sort allocation
    // per call; inherited/non-enumerable values are included exactly as the
    // native formatter would read them.
    + 'if(o&&typeof o==="object"){'
    + 'for(var i=0;i<DTF_OPT_NAMES.length;i++){var v=o[DTF_OPT_NAMES[i]];if(v!==undefined){key+="\\u0001"+DTF_OPT_NAMES[i]+"="+String(v);}}'
    + '}'
    // Scan newest → oldest: hits are moved to the tail, so the hottest option
    // shape (the one used by the previous format call) matches on the FIRST
    // comparison instead of walking the whole cache.
    + 'for(var j=FMT_KEYS.length-1;j>=0;j--){'
    + 'if(FMT_KEYS[j]===key){'
    + 'var hit=FMT_VALS[j];'
    + 'if(j!==FMT_KEYS.length-1){FMT_KEYS.splice(j,1);FMT_VALS.splice(j,1);FMT_KEYS.push(key);FMT_VALS.push(hit);}'
    + 'return hit;'
    + '}'
    + '}'
    + 'var dtf=new PatchedDTF(l,o);'
    + 'var entry={dtf:dtf,fmt:dtf.format};'
    + 'if(FMT_KEYS.length>=FMT_CAP){FMT_KEYS.shift();FMT_VALS.shift();}'
    + 'FMT_KEYS.push(key);FMT_VALS.push(entry);'
    + 'return entry;'
    + '};'
    + '}catch(_e){}'
    // P2-10: Intl.NumberFormat / RelativeTimeFormat / Collator default locale
    // parity. A bare `new Intl.NumberFormat()` normally resolves to the host
    // locale (e.g. en-US on the device); the profile locale must win so a
    // zh-CN profile does not leak the host default through `.resolvedOptions()`.
    // Every step is independently guarded so any engine (or Node VM) that
    // lacks one constructor still installs the others.
    + 'function patchIntlLocaleDefault(ctorName){'
    + 'try{'
    + 'var Orig=Intl[ctorName];'
    + 'if(typeof Orig!=="function"){return;}'
    + 'var Patched=function(locales,options){'
    + 'var l=locales;'
    + 'if(arguments.length===0||l===undefined||l===null){l=locale;}'
    + 'else if(Object.prototype.toString.call(l)==="[object Array]"&&l.length===0){l=locale;}'
    + 'return new Orig(l,options);'
    + '};'
    + 'Patched.prototype=Orig.prototype;'
    + 'try{Object.defineProperty(Patched.prototype,"constructor",{value:Patched,writable:true,configurable:true});}catch(_e){}'
    // Preserve EVERY static the native constructor exposes — most importantly
    // `supportedLocalesOf`, which pages feature-detect and call. copyStatics
    // keeps the native descriptor (non-enumerable) instead of the enumerable
    // own property a plain assignment would create.
    + 'copyStatics(Orig,Patched);'
    + 'markNative(Patched);'
    + 'try{Object.defineProperty(Patched,"name",{value:ctorName,enumerable:false});}catch(_e){}'
    // Native Intl constructor slots are non-enumerable; `def` would leak the
    // replacement through Object.keys(Intl).
    + 'defHidden(Intl,ctorName,Patched);'
    + '}catch(_e){}'
    + '}'
    + 'patchIntlLocaleDefault("NumberFormat");'
    + 'patchIntlLocaleDefault("RelativeTimeFormat");'
    + 'patchIntlLocaleDefault("Collator");'
    // PluralRules resolves a default locale exactly like the other Intl
    // constructors; leaving it native would leak the host locale.
    + 'patchIntlLocaleDefault("PluralRules");'
    // 4b. Date virtualization
    // Invalid dates (new Date(NaN)) must behave like the native engine: every
    // local-time getter returns NaN, string methods return "Invalid Date".
    + 'Date.prototype.getTimezoneOffset=function(){'
    + 'var t=NativeGetTime.call(this);'
    + 'try{return isNaN(t)?NaN:tzOffsetFor(t);}catch(_e){return TZ_OFF;}};'
    + 'markNative(Date.prototype.getTimezoneOffset);'
    + 'function pad2(n){return (n<10?"0":"")+n;}'
    // Zero-allocation calendar decomposition. The old version allocated a
    // Date (plus tzOffsetFor's own two Dates) on EVERY getHours()/getDate()
    // call; a React chat list calls these thousands of times per scroll
    // frame. Pure integer arithmetic on the already-offset epoch ms keeps
    // every field exact while allocating nothing (the shared DP record is
    // fully written before return and read immediately by the caller).
    //
    // One-entry memo keyed by the exact epoch-ms value: a React render reads
    // getFullYear/getMonth/getDate/getHours on the SAME Date in sequence, so
    // the 2nd..nth getter becomes a single identity check. NaN never equals
    // itself, so invalid dates still recompute and return NaN fields.
    + 'var DP={y:0,mo:0,dd:0,h:0,mi:0,s:0,ms:0,wd:0,off:0};'
    + 'var DP_T=NaN;'
    + 'function dateParts(t){'
    + 'if(t===DP_T){return DP;}'
    + 'var off=tzOffsetFor(t);'
    + 'var local=t-off*60000;'
    + 'var days=mfloor(local/86400000);'
    + 'var rem=local-days*86400000;'
    + 'DP.h=mfloor(rem/3600000);rem-=DP.h*3600000;'
    + 'DP.mi=mfloor(rem/60000);rem-=DP.mi*60000;'
    + 'DP.s=mfloor(rem/1000);DP.ms=rem-DP.s*1000;'
    + 'DP.wd=((days+4)%7+7)%7;'
    + 'var z=days+719468;'
    + 'var era=mfloor(z/146097);'
    + 'var doe=z-era*146097;'
    + 'var yoe=mfloor((doe-mfloor(doe/1460)+mfloor(doe/36524)-mfloor(doe/146096))/365);'
    + 'var doy=doe-(365*yoe+mfloor(yoe/4)-mfloor(yoe/100));'
    + 'var mp=mfloor((5*doy+2)/153);'
    + 'DP.dd=doy-mfloor((153*mp+2)/5)+1;'
    // m is 1-based (March=3); Date#getMonth and MO[] are 0-based.
    + 'var m=mp<10?mp+3:mp-9;'
    + 'DP.mo=m-1;'
    + 'DP.y=yoe+era*400+(m<=2?1:0);'
    + 'DP.off=off;'
    + 'DP_T=t;'
    + 'return DP;'
    + '}'
    + 'var WD=["Sun","Mon","Tue","Wed","Thu","Fri","Sat"];'
    + 'var MO=["Jan","Feb","Mar","Apr","May","Jun","Jul","Aug","Sep","Oct","Nov","Dec"];'
    + 'function usDateString(t){var p=dateParts(t);return MO[p.mo]+" "+pad2(p.dd)+" "+p.y;}'
    + 'function usTimeString(t){var p=dateParts(t);return pad2(p.h)+":"+pad2(p.mi)+":"+pad2(p.s)+" "+fmtOffset(p.off)+" ("+tzNameOf(p.off)+")";}'
    + 'var toStrPrefix=function(t){var p=dateParts(t);return WD[p.wd]+" "+MO[p.mo]+" "+pad2(p.dd)+" "+p.y+" ";};'
    // Local-time getters: without these a site can compare getHours() (real
    // device wall clock) with getTimezoneOffset() (spoofed) and detect the
    // mismatch instantly. Every getter delegates to the same dateParts();
    // invalid dates naturally produce NaN fields, matching the engine.
    + 'Date.prototype.getFullYear=function(){return dateParts(NativeGetTime.call(this)).y;};'
    + 'markNative(Date.prototype.getFullYear);'
    + 'Date.prototype.getYear=function(){return dateParts(NativeGetTime.call(this)).y-1900;};'
    + 'markNative(Date.prototype.getYear);'
    + 'Date.prototype.getMonth=function(){return dateParts(NativeGetTime.call(this)).mo;};'
    + 'markNative(Date.prototype.getMonth);'
    + 'Date.prototype.getDate=function(){return dateParts(NativeGetTime.call(this)).dd;};'
    + 'markNative(Date.prototype.getDate);'
    + 'Date.prototype.getDay=function(){return dateParts(NativeGetTime.call(this)).wd;};'
    + 'markNative(Date.prototype.getDay);'
    + 'Date.prototype.getHours=function(){return dateParts(NativeGetTime.call(this)).h;};'
    + 'markNative(Date.prototype.getHours);'
    + 'Date.prototype.getMinutes=function(){return dateParts(NativeGetTime.call(this)).mi;};'
    + 'markNative(Date.prototype.getMinutes);'
    + 'Date.prototype.getSeconds=function(){return dateParts(NativeGetTime.call(this)).s;};'
    + 'markNative(Date.prototype.getSeconds);'
    + 'Date.prototype.getMilliseconds=function(){return dateParts(NativeGetTime.call(this)).ms;};'
    + 'markNative(Date.prototype.getMilliseconds);'
    + 'Date.prototype.toDateString=function(){var t=NativeGetTime.call(this);return isNaN(t)?"Invalid Date":toStrPrefix(t).trim();};'
    + 'markNative(Date.prototype.toDateString);'
    + 'Date.prototype.toTimeString=function(){var t=NativeGetTime.call(this);return isNaN(t)?"Invalid Date":usTimeString(t);};'
    + 'markNative(Date.prototype.toTimeString);'
    + 'var origToString=Date.prototype.toString;'
    // One dateParts() pass builds the whole string (the old form ran it twice).
    + 'Date.prototype.toString=function(){var t=NativeGetTime.call(this);if(isNaN(t)){return "Invalid Date";}var p=dateParts(t);return WD[p.wd]+" "+MO[p.mo]+" "+pad2(p.dd)+" "+p.y+" "+pad2(p.h)+":"+pad2(p.mi)+":"+pad2(p.s)+" "+fmtOffset(p.off)+" ("+tzNameOf(p.off)+")";};'
    + 'markNative(Date.prototype.toString);'
    // toLocale* go through the bounded formatter LRU; `fmt` is the cached
    // bound format function, so a cache hit allocates only the result string.
    // toLocaleString applies the NATIVE date+time defaults (year/month/day/
    // hour/minute/second) when the caller supplies no component options —
    // `new Intl.DateTimeFormat()` alone defaults to date-only, so passing the
    // bare options through would emit `1/15/2025` where the engine emits
    // `1/15/2025, 12:00:00 PM` (a trivially detectable parity leak).
    // Iteration 49D hot-path: the no-options call reuses ONE module-scope
    // default options shape instead of allocating `{}` + 3–6 writes per
    // formatted timestamp (a streaming chat list re-formats timestamps on
    // every render). The object is read-only here — fmtFor() only keys it and
    // PatchedDTF() clones it — so sharing it is unobservable.
    + 'var LOCALE_DT_DEFAULTS={year:"numeric",month:"numeric",day:"numeric",hour:"numeric",minute:"numeric",second:"numeric"};'
    + 'var LOCALE_DATE_DEFAULTS={year:"numeric",month:"numeric",day:"numeric"};'
    + 'var LOCALE_TIME_DEFAULTS={hour:"numeric",minute:"numeric",second:"numeric"};'
    // P1-3: ECMA-402 ToDateTimeOptions. Defaults are added ONLY when the caller
    // requested no component of the required kind (date: weekday/year/month/
    // day; time: dayPeriod/hour/minute/second/fractionalSecondDigits; any:
    // both) and no dateStyle/timeStyle. `era`/`timeZoneName` never count. The
    // old code forced every missing date (or time) field, so
    // `{hour:"2-digit",minute:"2-digit"}` grew seconds, `{weekday:"long"}`
    // became a full date, and `{dateStyle}` + injected `year` threw into the
    // US-string fallback. Options that already name a component are passed
    // through untouched (fmtFor/PatchedDTF read them with Get, so inherited
    // options survive and nothing is allocated); otherwise a fresh copy gets
    // the defaults, so the caller's object is never mutated.
    // `kind`: 0 = toLocaleString ("any"/"all"), 1 = date, 2 = time.
    + 'var LOCALE_DATE_KEYS=["weekday","year","month","day"];'
    + 'var LOCALE_TIME_KEYS=["dayPeriod","hour","minute","second","fractionalSecondDigits"];'
    + 'function hasLocaleKey(o,keys){for(var i=0;i<keys.length;i++){if(o[keys[i]]!==undefined){return true;}}return false;}'
    + 'function localeOptions(o,kind,defaults){'
    + 'if(!o||(typeof o!=="object"&&typeof o!=="function")){return defaults;}'
    + 'if(o.dateStyle!==undefined||o.timeStyle!==undefined){return o;}'
    + 'if(kind!==2&&hasLocaleKey(o,LOCALE_DATE_KEYS)){return o;}'
    + 'if(kind!==1&&hasLocaleKey(o,LOCALE_TIME_KEYS)){return o;}'
    + 'var opt=Object.create(null);'
    + 'for(var i=0;i<DTF_OPT_NAMES.length;i++){var v=o[DTF_OPT_NAMES[i]];if(v!==undefined){opt[DTF_OPT_NAMES[i]]=v;}}'
    + 'if(kind!==2){opt.year="numeric";opt.month="numeric";opt.day="numeric";}'
    + 'if(kind!==1){opt.hour="numeric";opt.minute="numeric";opt.second="numeric";}'
    + 'return opt;'
    + '}'
    + 'Date.prototype.toLocaleString=function(l,o){'
    + 'var t=NativeGetTime.call(this);if(isNaN(t)){return "Invalid Date";}'
    + 'try{return fmtFor(l,localeOptions(o,0,LOCALE_DT_DEFAULTS)).fmt(this);}catch(_e){return toStrPrefix(t)+usTimeString(t);}};'
    + 'markNative(Date.prototype.toLocaleString);'
    // P2-11: ECMA-402 native defaults are month/day `numeric` and hour/
    // minute/second `numeric` (NOT `long` / `2-digit`). `2-digit` would emit
    // `09:05:07 AM` where V8 emits `9:05:07 AM` — a one-glance parity leak.
    // A style of the other kind is a native TypeError (after the NaN check),
    // raised outside the fallback try so pages see the engine behaviour.
    + 'Date.prototype.toLocaleDateString=function(l,o){'
    + 'var t=NativeGetTime.call(this);if(isNaN(t)){return "Invalid Date";}'
    + 'if(o&&o.timeStyle!==undefined){throw new TypeError("Invalid option : timeStyle");}'
    + 'try{return fmtFor(l,localeOptions(o,1,LOCALE_DATE_DEFAULTS)).fmt(this);}catch(_e){return usDateString(t);}};'
    + 'markNative(Date.prototype.toLocaleDateString);'
    + 'Date.prototype.toLocaleTimeString=function(l,o){'
    + 'var t=NativeGetTime.call(this);if(isNaN(t)){return "Invalid Date";}'
    + 'if(o&&o.dateStyle!==undefined){throw new TypeError("Invalid option : dateStyle");}'
    + 'try{return fmtFor(l,localeOptions(o,2,LOCALE_TIME_DEFAULTS)).fmt(this);}catch(_e){return usTimeString(t).split(" ")[0];}};'
    + 'markNative(Date.prototype.toLocaleTimeString);'

    // ===== 4c. Date constructor + Date.parse virtualization =====
    // P1-APP-7: patching only the getters still lets a site construct a Date
    // from LOCAL components (`new Date(2025,0,1)`) or parse a timezone-less
    // ISO string; both use the ENGINE's real timezone (Asia/Shanghai here)
    // and expose the device location. The constructor and Date.parse are
    // wrapped so components/strings are interpreted in the spoofed US zone.
    + 'try{'
    + 'var OrigDate=Date;'
    + 'var ISO_LOCAL_RE=/^(\\d{4})-(\\d{2})-(\\d{2})[T ](\\d{2}):(\\d{2})(?::(\\d{2})(?:\\.(\\d{1,3}))?)?$/;'
    // P2-9: resolve the DST offset at the CANDIDATE instant, then re-derive
    // ONCE. A single `off1 = tzOffsetFor(asUtc)` read the offset at the
    // pre-shift UTC instant, which is wrong by 60 min for any wall-clock time
    // that lands after a DST transition (the classic 4-hour-off error for a
    // zone whose standard offset straddles the change). The second pass keeps
    // the pre-transition `off1` for the non-existent spring-forward hour (the
    // candidate does not exist, so no "correct" answer exists) and therefore
    // never oscillates between two offsets.
    // The re-derived candidate is only taken when it is self-consistent (its
    // own offset is off2). In the spring-forward gap (e.g. 02:30 on the March
    // transition day) neither offset round-trips; the old code still took
    // off2 and produced 01:30 standard time, while engines (ECMA-262 UTC())
    // keep the pre-transition offset and produce 03:30 daylight time.
    + 'function localToUtcMs(asUtc){'
    + 'var off1=tzOffsetFor(asUtc);'
    + 'var cand=asUtc+off1*60000;'
    + 'var off2=tzOffsetFor(cand);'
    + 'if(off2!==off1){var cand2=asUtc+off2*60000;if(tzOffsetFor(cand2)===off2){cand=cand2;}}'
    + 'return cand;'
    + '}'
    // P1-2: local-time SETTERS. With only the getters virtualized,
    // `d.setHours(0,0,0,0)` ran in the HOST zone while getHours() reported the
    // persona zone (start-of-day became 11:00 for Shanghai host / US persona).
    // ECMA-262 defines setX(args) as "setUTCX(args) applied to LocalTime(t),
    // then UTC()". So the persona local value goes into a scratch native Date,
    // the native setUTC* twin consumes the caller's ARGUMENTS VERBATIM (same
    // ToNumber order, present-vs-absent semantics, no 0–99 year mapping,
    // setFullYear's NaN → +0 rule), and the result goes back to UTC through
    // localToUtcMs (DST aware). The receiver is checked by NativeGetTime first,
    // so non-Date receivers still throw the native TypeError.
    + 'function patchLocalSetter(name){'
    + 'try{'
    + 'var proto=OrigDate.prototype,orig=proto[name],utcSet=proto["setUTC"+name.substring(3)];'
    + 'if(typeof orig!=="function"||typeof utcSet!=="function"){return;}'
    + 'var fn=function(){'
    + 'var t=NativeGetTime.call(this);'
    + 'var scratch=new NativeDate(t===t?t-tzOffsetFor(t)*60000:NaN);'
    + 'var local=utcSet.apply(scratch,arguments);'
    + 'return NativeSetTime.call(this,local===local?localToUtcMs(local):NaN);'
    + '};'
    + 'try{Object.defineProperty(fn,"name",{value:name,configurable:true});Object.defineProperty(fn,"length",{value:orig.length,configurable:true});}catch(_e){}'
    + 'proto[name]=markNative(fn);'
    + '}catch(_e){}'
    + '}'
    + 'var LOCAL_SETTERS=["setMilliseconds","setSeconds","setMinutes","setHours","setDate","setMonth","setFullYear"];'
    + 'for(var lsi=0;lsi<LOCAL_SETTERS.length;lsi++){patchLocalSetter(LOCAL_SETTERS[lsi]);}'
    // Annex B setYear has no setUTC twin: MakeFullYear (0–99 → 1900+), then
    // the same path as setFullYear(year) (month/date/time kept, NaN → +0).
    + 'try{'
    + 'if(typeof OrigDate.prototype.setYear==="function"){'
    + 'var origSetYear=OrigDate.prototype.setYear,utcSetFullYear=OrigDate.prototype.setUTCFullYear;'
    + 'var patchedSetYear=function(year){'
    + 'var t=NativeGetTime.call(this);'
    + 'var y=+year;'
    + 'if(y===y){var yi=y<0?-mfloor(-y):mfloor(y);if(yi>=0&&yi<=99){y=1900+yi;}}'
    + 'var scratch=new NativeDate(t===t?t-tzOffsetFor(t)*60000:NaN);'
    + 'var local=utcSetFullYear.call(scratch,y);'
    + 'return NativeSetTime.call(this,local===local?localToUtcMs(local):NaN);'
    + '};'
    + 'try{Object.defineProperty(patchedSetYear,"name",{value:"setYear",configurable:true});Object.defineProperty(patchedSetYear,"length",{value:origSetYear.length,configurable:true});}catch(_e){}'
    + 'OrigDate.prototype.setYear=markNative(patchedSetYear);'
    + '}'
    + '}catch(_e){}'
    + 'function isoLocalToUtcMs(str){'
    + 'try{'
    + 'var m=ISO_LOCAL_RE.exec(str);'
    + 'if(!m){return null;}'
    + 'var ms=m[7]?parseInt((m[7]+"00").substring(0,3),10):0;'
    + 'var utc=OrigDate.UTC(parseInt(m[1],10),parseInt(m[2],10)-1,parseInt(m[3],10),'
    + 'parseInt(m[4],10),parseInt(m[5],10),m[6]?parseInt(m[6],10):0,ms);'
    + 'if(isNaN(utc)){return null;}'
    + 'return localToUtcMs(utc);'
    + '}catch(_e){return null;}'
    + '}'
    // No per-call arguments array: `new Date()` is on the hottest React
    // paths and the old slice() allocated an array even for zero args.
    + 'function PatchedDate(){'
    + 'var n=arguments.length;'
    + 'if(!(this instanceof PatchedDate)){try{return new PatchedDate().toString();}catch(_e){return OrigDate();}}'
    + 'if(n===0){return new OrigDate();}'
    + 'if(n===1){'
    + 'var v=arguments[0];'
    + 'if(typeof v==="string"){var shifted=isoLocalToUtcMs(v);if(shifted!==null){return new OrigDate(shifted);}}'
    + 'return new OrigDate(v);'
    + '}'
    + 'var y=Number(arguments[0]);'
    + 'var mo=Number(arguments[1]);'
    + 'var dd=n>2?Number(arguments[2]):1;'
    + 'var hh=n>3?Number(arguments[3]):0;'
    + 'var mi=n>4?Number(arguments[4]):0;'
    + 'var ss=n>5?Number(arguments[5]):0;'
    + 'var mms=n>6?Number(arguments[6]):0;'
    + 'var asUtc=OrigDate.UTC(y,mo,dd,hh,mi,ss,mms);'
    + 'if(isNaN(asUtc)){return new OrigDate(NaN);}'
    + 'return new OrigDate(localToUtcMs(asUtc));'
    + '}'
    + 'PatchedDate.prototype=OrigDate.prototype;'
    + 'PatchedDate.parse=function(str){'
    + 'try{if(typeof str==="string"){var shifted=isoLocalToUtcMs(str);if(shifted!==null){return shifted;}}}catch(_e){}'
    + 'return OrigDate.parse.apply(OrigDate,arguments);'
    + '};'
    // Date.now / Date.UTC (and anything else the engine adds) must survive the
    // wrapper with their native non-enumerable descriptors. `parse` is defined
    // above, so copyStatics leaves the wrapped version untouched.
    + 'copyStatics(OrigDate,PatchedDate);'
    + 'markNative(PatchedDate);markNative(PatchedDate.parse);'
    + 'try{Object.defineProperty(PatchedDate,"name",{value:"Date",enumerable:false});}catch(_e){}'
    // `Date.prototype.constructor` must not recover the native constructor.
    + 'try{Object.defineProperty(OrigDate.prototype,"constructor",{value:PatchedDate,writable:true,configurable:true});}catch(_e){}'
    + 'try{def(window,"Date",PatchedDate);}catch(_e){}'
    + '}catch(_e){}'

    // ===== 5. canvas noise =====
    + (fp.canvasNoiseEnabled ? buildCanvasNoiseJs() : '')

    // ===== 6. webgl spoofing & noise =====
    + (fp.webglNoiseEnabled ? buildWebGLJs() : '')

    // ===== 7. audio noise =====
    + (fp.audioNoiseEnabled ? buildAudioNoiseJs() : '')

    // ===== 8. client rects noise =====
    + (fp.clientRectsNoiseEnabled ? buildClientRectsJs() : '')

    // ===== 9. WebRTC guard =====
    + (fp.webrtcProtectionEnabled ? buildWebRtcGuardJs() : '')

    // ===== 10. iframe propagation =====
    + buildIframePropagationJs()

    // ===== footer =====
    + '}catch(__museErr){}'
    + '})();';
  return js;
}

/** Canvas 2D + OffscreenCanvas deterministic noise patch script. */
function buildCanvasNoiseJs(): string {
  return ''
    + 'try{'
    + 'var origGetImageData=CanvasRenderingContext2D.prototype.getImageData;'
    + 'var origOffGetImageData=typeof OffscreenCanvasRenderingContext2D!=="undefined"?'
    + 'OffscreenCanvasRenderingContext2D.prototype.getImageData:null;'
    + 'function perturbImage(img,sx,sy){'
    + 'var d=img.data,w=mmin(img.width,64),h=mmin(img.height,64);'
    + 'for(var y=0;y<h;y++){for(var x=0;x<w;x++){'
    + 'var i=(y*img.width+x)*4;'
    + 'for(var c=0;c<3;c++){var n=noiseFor(SEED,sx+x,sy+y,i+c);if(d[i+c]!==0&&d[i+c]!==255){d[i+c]=mmax(0,mmin(255,d[i+c]+n));}}'
    + '}}}'
    // Native encoders require a receiver of their own canvas type. Read the
    // copy through its native context so the public hook never adds noise twice.
    + 'function exportCanvas(source,offscreen){'
    + 'try{'
    + 'if(offscreen?!(typeof OffscreenCanvas!=="undefined"&&source instanceof OffscreenCanvas):!(source instanceof HTMLCanvasElement))return source;'
    + 'var w=source.width,h=source.height;if(!w||!h)return source;'
    + 'var copy=offscreen?new OffscreenCanvas(w,h):document.createElement("canvas");'
    + 'if(!offscreen){copy.width=w;copy.height=h;}'
    + 'var ctx=copy.getContext("2d");ctx.drawImage(source,0,0);'
    + 'var read=offscreen?(origOffGetImageData||ctx.getImageData):origGetImageData;'
    + 'var img=read.call(ctx,0,0,mmin(w,64),mmin(h,64));'
    + 'perturbImage(img,0,0);ctx.putImageData(img,0,0);return copy;'
    + '}catch(_e){return source;}}'
    + 'var origToDataURL=HTMLCanvasElement.prototype.toDataURL;'
    + 'HTMLCanvasElement.prototype.toDataURL=function(){'
    + 'return origToDataURL.apply(exportCanvas(this,false),arguments);};'
    + 'markNative(HTMLCanvasElement.prototype.toDataURL);'
    + 'var origToBlob=HTMLCanvasElement.prototype.toBlob;'
    + 'HTMLCanvasElement.prototype.toBlob=function(cb,type,q){'
    + 'return origToBlob.apply(exportCanvas(this,false),arguments);};'
    + 'markNative(HTMLCanvasElement.prototype.toBlob);'
    + 'CanvasRenderingContext2D.prototype.getImageData=function(sx,sy,sw,sh){'
    + 'var img=origGetImageData.apply(this,arguments);'
    + 'try{perturbImage(img,sx,sy);}catch(_e){}'
    + 'return img;};'
    + 'markNative(CanvasRenderingContext2D.prototype.getImageData);'
    + 'if(typeof OffscreenCanvas!=="undefined"&&OffscreenCanvas.prototype&&OffscreenCanvas.prototype.convertToBlob){'
    + 'var origConvert=OffscreenCanvas.prototype.convertToBlob;'
    + 'OffscreenCanvas.prototype.convertToBlob=function(){'
    + 'return origConvert.apply(exportCanvas(this,true),arguments);};'
    + 'markNative(OffscreenCanvas.prototype.convertToBlob);'
    + '}'
    + '}catch(_e){}';
}

/** WebGL vendor/renderer spoof + readPixels noise script. */
function buildWebGLJs(): string {
  return ''
    + 'try{'
    + 'var UNMASKED_VENDOR=37445,UNMASKED_RENDERER=37446,VENDOR=7936,RENDERER=7937;'
    + 'function patchGL(proto){'
    + 'if(!proto){return;}'
    + 'var origGetParameter=proto.getParameter;'
    + 'proto.getParameter=function(p){'
    + 'if(p===UNMASKED_VENDOR||p===VENDOR){return CFG.webglVendor;}'
    + 'if(p===UNMASKED_RENDERER||p===RENDERER){return CFG.webglRenderer;}'
    + 'return origGetParameter.apply(this,arguments);};'
    + 'markNative(proto.getParameter);'
    + 'if(proto.readPixels){'
    + 'var origReadPixels=proto.readPixels;'
    + 'proto.readPixels=function(x,y,w,h,fmt,type,pixels){'
    + 'var r=origReadPixels.apply(this,arguments);'
    + 'try{'
    + 'if(pixels&&(pixels instanceof Uint8Array||pixels instanceof Uint8ClampedArray)&&pixels.length){'
    + 'var cnt=mmin(pixels.length,256);'
    + 'for(var i=0;i<cnt;i++){var n=noiseFor(SEED,x+i,y,i);if(pixels[i]!==0&&pixels[i]!==255){pixels[i]=mmax(0,mmin(255,pixels[i]+n));}}'
    + '}'
    + '}catch(_e){}'
    + 'return r;};'
    + 'markNative(proto.readPixels);}'
    + '}'
    + 'if(typeof WebGLRenderingContext!=="undefined"){patchGL(WebGLRenderingContext.prototype);}'
    + 'if(typeof WebGL2RenderingContext!=="undefined"){patchGL(WebGL2RenderingContext.prototype);}'
    + '}catch(_e){}';
}

/** AudioContext deterministic noise script. */
function buildAudioNoiseJs(): string {
  return ''
    + 'try{'
    // Deterministic per-profile noise tables built once from the seeded
    // PRNG; per-call work is a bounded add loop with no PRNG churn.
    //
    // Amplitudes are deliberately tiny (sub-audible) but sized to survive
    // Float32 quantization: channel samples near 1.0 resolve at ~1.2e-7 and
    // analyser dB bins near -100 dB resolve at ~7.6e-6. A smaller dither
    // would be rounded away on the hottest paths and make every profile's
    // hash identical.
    + 'var AUDIO_NOISE=new Float32Array(512);'
    + 'for(var an=0;an<512;an++){AUDIO_NOISE[an]=(prng()-0.5)*2e-6;}'
    + 'var ANALYSER_NOISE=new Float32Array(256);'
    + 'for(var bn=0;bn<256;bn++){ANALYSER_NOISE[bn]=(prng()-0.5)*1e-5;}'
    + 'var ANALYSER_FLOOR=-100;'
    + 'function finiteNumber(v){return typeof v==="number"&&isFinite(v);}'
    // getChannelData returns the LIVE backing store, so adding noise on every
    // read would accumulate with the page's call count and drift the samples.
    // A per-(buffer, channel) bitmask makes the dither one-shot and keeps
    // playback intact (pages fill a fresh buffer through the first read; the
    // fingerprint read of a rendered buffer still sees the perturbation).
    + 'var AUDIO_PATCHED=(typeof WeakMap!=="undefined")?new WeakMap():null;'
    + 'if(typeof AudioBuffer!=="undefined"&&AudioBuffer.prototype&&AudioBuffer.prototype.getChannelData){'
    + 'var origGetChannelData=AudioBuffer.prototype.getChannelData;'
    + 'AudioBuffer.prototype.getChannelData=function(ch){'
    + 'var data=origGetChannelData.apply(this,arguments);'
    + 'try{'
    + 'var chIdx=(typeof ch==="number"&&ch>=0)?(ch|0):0;'
    + 'var bit=1<<chIdx;'
    + 'var mask=AUDIO_PATCHED?AUDIO_PATCHED.get(this):undefined;'
    + 'if(typeof mask!=="number"){mask=0;}'
    + 'if(!AUDIO_PATCHED||(mask&bit)===0){'
    + 'for(var i=0;i<data.length&&i<512;i++){'
    + 'var sample=data[i];'
    + 'data[i]=finiteNumber(sample)?sample+AUDIO_NOISE[i]:AUDIO_NOISE[i];'
    + '}'
    + 'if(AUDIO_PATCHED){try{AUDIO_PATCHED.set(this,mask|bit);}catch(_e){}}'
    + '}'
    + '}catch(_e){}'
    + 'return data;};'
    + 'markNative(AudioBuffer.prototype.getChannelData);}'
    + 'if(typeof AnalyserNode!=="undefined"&&AnalyserNode.prototype&&AnalyserNode.prototype.getFloatFrequencyData){'
    + 'var origGetFloatFreq=AnalyserNode.prototype.getFloatFrequencyData;'
    + 'AnalyserNode.prototype.getFloatFrequencyData=function(arr){'
    + 'var r=origGetFloatFreq.apply(this,arguments);'
    + 'try{'
    + 'for(var i=0;i<arr.length&&i<256;i++){'
    // A silent analyser legally reports -Infinity (20*log10(0)). Adding a
    // finite dither to -Infinity leaves -Infinity, which turns any page's
    // weighted sum into Infinity and collapses every profile to one constant
    // hash. Floor the bin at the Web Audio minDecibels default (-100 dB)
    // first, then apply the seed dither so the output is finite and distinct.
    + 'var db=arr[i];'
    + 'arr[i]=(finiteNumber(db)?db:ANALYSER_FLOOR)+ANALYSER_NOISE[i];'
    + '}'
    + '}catch(_e){}'
    + 'return r;};'
    + 'markNative(AnalyserNode.prototype.getFloatFrequencyData);}'
    + '}catch(_e){}';
}

/** ClientRects deterministic sub-pixel noise script. */
function buildClientRectsJs(): string {
  return ''
    + 'try{'
    // Offsets are hashed ONCE from the profile seed. The patched
    // getBoundingClientRect/getClientRects wrappers (called thousands of
    // times per second during scrolling) only add two precomputed numbers —
    // no hashing, no regex, no defineProperty, one rect object per result.
    //
    // The jitter is a pure sub-pixel TRANSLATION (±0.0001 px): every edge
    // moves by the same offset and width/height stay untouched, so
    // `right-left === width` / `bottom-top === height` still hold. Adding
    // the offset to width/height as well would report a rectangle whose
    // own fields disagree — a trivially detectable and unrealistic shape —
    // while still being far too small to affect layout or scrolling.
    + 'var RECT_DX=noiseFor(SEED,1,0,1)*0.0001;'
    + 'var RECT_DY=noiseFor(SEED,0,1,2)*0.0001;'
    // Prefer the native DOMRect constructor: it produces a genuine DOMRect
    // (right === x + width, bottom === y + height, instanceof DOMRect) with
    // no JS property-map setup. Probed ONCE here; engines without a
    // constructible DOMRect fall back to the shape-stable JRect.
    + 'var DOMRectCtor=null;'
    + 'try{if(typeof DOMRect==="function"){var __probeRect=new DOMRect(0,0,0,0);if(__probeRect&&__probeRect.width===0&&__probeRect.height===0){DOMRectCtor=DOMRect;}}}catch(_e){}'
    // `rect` is the translated x origin (the parameter name keeps the emitted
    // helper contract stable); y/width/height follow as plain numbers, so the
    // fallback constructor never allocates an intermediate rect object.
    + 'function JRect(rect){'
    + 'var y=arguments[1],w=arguments[2],h=arguments[3];'
    + 'this.x=rect;this.y=y;'
    + 'this.width=w;this.height=h;'
    + 'this.top=y;this.right=rect+w;this.bottom=y+h;this.left=rect;'
    + '}'
    + 'try{Object.defineProperty(JRect.prototype,"toJSON",'
    + '{value:function(){return this;},enumerable:false,configurable:true,writable:true});}'
    + 'catch(_e){JRect.prototype.toJSON=function(){return this;};}'
    // One monomorphic helper per result (V8 inlines it); no hashing, no
    // descriptors, no intermediate collections — just the precomputed
    // translation applied to a native DOMRect (JRect fallback).
    + 'function jitterRect(rect){if(!rect){return rect;}return DOMRectCtor?new DOMRectCtor(rect.x+RECT_DX,rect.y+RECT_DY,rect.width,rect.height):new JRect(rect.x+RECT_DX,rect.y+RECT_DY,rect.width,rect.height);}'
    + 'function listItem(idx){return this[idx];}'
    // Plain indexed loop, one rect per entry, shared item() — no per-element
    // wrapper closures and no intermediate maps.
    + 'function jitterList(list){'
    + 'try{var n=list?list.length:0;var out=new Array(n);'
    + 'for(var i=0;i<n;i++){var r=list[i];out[i]=DOMRectCtor?new DOMRectCtor(r.x+RECT_DX,r.y+RECT_DY,r.width,r.height):new JRect(r.x+RECT_DX,r.y+RECT_DY,r.width,r.height);}'
    + 'out.item=listItem;return out;}catch(_e){return list;}}'
    + 'function patchRectProto(proto){'
    + 'if(!proto){return;}'
    + 'var origGBCR=proto.getBoundingClientRect;'
    + 'if(origGBCR){proto.getBoundingClientRect=function(){'
    + 'return jitterRect(origGBCR.call(this));};'
    + 'markNative(proto.getBoundingClientRect);}'
    + 'var origGCRs=proto.getClientRects;'
    + 'if(origGCRs){proto.getClientRects=function(){'
    + 'return jitterList(origGCRs.call(this));};'
    + 'markNative(proto.getClientRects);}'
    + '}'
    + 'if(typeof Element!=="undefined"){patchRectProto(Element.prototype);}'
    + 'if(typeof Range!=="undefined"){patchRectProto(Range.prototype);}'
    + '}catch(_e){}';
}

/**
 * Bulletproof WebRTC IP-leak lockdown.
 *
 * Emitted WITHOUT an outer try/catch on purpose: `patchWebRtcOnWindow` must
 * be declared in the main IIFE `try{}` block so the later iframe-propagation
 * block (strict-mode block scoping) can still see it. All risky work is
 * guarded individually inside the function.
 *
 * Defense in depth, for the main window AND every same-origin iframe:
 *  - constructor: clone config, force `iceServers=[]`,
 *    `iceTransportPolicy='relay'`, `iceCandidatePoolSize=0`;
 *  - `setConfiguration()`: re-force the same lock (a site cannot re-enable
 *    STUN / `all` after construction);
 *  - `addEventListener('icecandidate')`: drop every non-relay candidate;
 *    `icecandidateerror` is silenced;
 *  - `onicecandidate`: registered through the NATIVE prototype descriptor so
 *    end-of-candidates (`ev.candidate === null`) still fires while every
 *    non-relay candidate is dropped; the getter returns the user's own fn;
 *  - `createOffer`/`createAnswer`/`setLocalDescription`: scrub SDP;
 *  - `localDescription`/`currentLocalDescription`/`pendingLocalDescription`:
 *    scrubbed getters;
 *  - `getStats()`: drops `local-candidate`, non-relay `candidate-pair`, and
 *    any `ip`/`address` field.
 *
 * `createDataChannel` is deliberately left working: sites probing WebRTC
 * keep functioning, but no non-relay candidate or IP is ever exposed.
 */
function buildWebRtcGuardJs(): string {
  return ''
    + 'function patchWebRtcOnWindow(win){'
    + 'if(!win){return;}'
    + 'try{'
    + 'if(win.__museRtcPatched===true){return;}'
    + 'Object.defineProperty(win,"__museRtcPatched",{value:true,enumerable:false,configurable:false,writable:false});'
    + '}catch(_markerErr){try{win.__museRtcPatched=true;}catch(_markerErr2){return;}}'
    // ---- SDP scrubbers (relay candidate lines only; wildcard c= lines) ----
    + 'function scrubSdp(sdp){'
    + 'try{'
    + 'if(typeof sdp!=="string"){return sdp;}'
    + 'var lines=sdp.split(/\\r\\n|\\r|\\n/);'
    + 'var out=[];'
    + 'for(var i=0;i<lines.length;i++){'
    + 'var line=lines[i];'
    + 'if(line.indexOf("a=candidate:")===0){'
    + 'if(line.indexOf(" typ relay")<0){continue;}'
    + '}else if(line.indexOf("c=IN IP4 ")===0){'
    + 'if(line.trim()!=="c=IN IP4 0.0.0.0"){line="c=IN IP4 0.0.0.0";}'
    + '}else if(line.indexOf("c=IN IP6 ")===0){'
    + 'if(line.trim()!=="c=IN IP6 ::"){line="c=IN IP6 ::";}'
    + '}'
    + 'out.push(line);'
    + '}'
    + 'return out.join("\\r\\n");'
    + '}catch(_e){return sdp;}'
    + '}'
    + 'function scrubDesc(desc){'
    + 'try{'
    + 'if(!desc||typeof desc!=="object"||typeof desc.sdp!=="string"){return desc;}'
    + 'return{type:desc.type,sdp:scrubSdp(desc.sdp)};'
    + '}catch(_e){return desc;}'
    + '}'
    + 'function isLeakyCandidate(cand){'
    + 'try{'
    + 'if(!cand||!cand.candidate||typeof cand.candidate!=="string"){return false;}'
    + 'if(cand.candidate.length===0){return false;}'
    + 'return cand.candidate.indexOf(" typ relay")<0;'
    + '}catch(_e){return false;}'
    + '}'
    + 'function guardPC(OrigPC){'
    + 'if(typeof OrigPC!=="function"){return OrigPC;}'
    + 'function PatchedPC(cfg,filters){'
    + 'var safe=cfg&&typeof cfg==="object"?Object.assign({},cfg):{};'
    + 'safe.iceServers=[];'
    + 'safe.iceTransportPolicy="relay";'
    + 'safe.iceCandidatePoolSize=0;'
    + 'var inst=new OrigPC(safe,filters);'
    // setConfiguration: cannot re-enable STUN / policy "all"
    + 'try{'
    + 'var origSetConfig=inst.setConfiguration;'
    + 'if(typeof origSetConfig==="function"){'
    + 'inst.setConfiguration=function(config){'
    + 'var next=config&&typeof config==="object"?Object.assign({},config):{};'
    + 'next.iceServers=[];next.iceTransportPolicy="relay";next.iceCandidatePoolSize=0;'
    + 'return origSetConfig.call(inst,next);};'
    + 'markNative(inst.setConfiguration);}'
    + '}catch(_e){}'
    // addEventListener('icecandidate') + silent icecandidateerror
    + 'try{'
    + 'var origAddEventListener=inst.addEventListener?inst.addEventListener.bind(inst):null;'
    + 'if(origAddEventListener){'
    + 'inst.addEventListener=function(type,listener,options){'
    + 'if(type==="icecandidate"&&typeof listener==="function"){'
    + 'var wrapped=function(ev){try{if(ev&&isLeakyCandidate(ev.candidate)){return;}}catch(_e){}return listener.call(this,ev);};'
    + 'return origAddEventListener(type,wrapped,options);}'
    + 'if(type==="icecandidateerror"&&typeof listener==="function"){'
    + 'var silent=function(ev){void ev;return;};'
    + 'return origAddEventListener(type,silent,options);}'
    + 'return origAddEventListener(type,listener,options);};'
    + 'markNative(inst.addEventListener);}'
    + '}catch(_e){}'
    // onicecandidate through the NATIVE prototype descriptor
    + 'try{'
    + 'var proto=OrigPC.prototype;'
    + 'var protoDesc=proto?Object.getOwnPropertyDescriptor(proto,"onicecandidate"):null;'
    + 'var storedHandler=null;'
    + 'var getHandler=function(){return storedHandler;};'
    + 'var setHandler=function(fn){'
    + 'storedHandler=typeof fn==="function"?fn:null;'
    + 'var wrapped=typeof fn==="function"?function(ev){try{if(ev&&isLeakyCandidate(ev.candidate)){return;}}catch(_e){}return fn.call(this,ev);}:fn;'
    + 'if(protoDesc&&protoDesc.set){try{protoDesc.set.call(inst,wrapped);}catch(_e){}}'
    + '};'
    + 'markNative(getHandler);markNative(setHandler);'
    + 'Object.defineProperty(inst,"onicecandidate",{'
    + 'configurable:true,enumerable:true,'
    + 'get:getHandler,set:setHandler'
    + '});'
    + '}catch(_e){}'
    // createOffer / createAnswer -> scrubbed descriptor promise
    + 'try{'
    + 'var origCreateOffer=inst.createOffer;'
    + 'if(typeof origCreateOffer==="function"){'
    + 'inst.createOffer=function(){'
    + 'var p=origCreateOffer.apply(inst,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(desc){return scrubDesc(desc);});};'
    + 'markNative(inst.createOffer);}'
    + '}catch(_e){}'
    + 'try{'
    + 'var origCreateAnswer=inst.createAnswer;'
    + 'if(typeof origCreateAnswer==="function"){'
    + 'inst.createAnswer=function(){'
    + 'var p=origCreateAnswer.apply(inst,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(desc){return scrubDesc(desc);});};'
    + 'markNative(inst.createAnswer);}'
    + '}catch(_e){}'
    // setLocalDescription scrubs the SDP it applies
    + 'try{'
    + 'var origSetLocalDescription=inst.setLocalDescription;'
    + 'if(typeof origSetLocalDescription==="function"){'
    + 'inst.setLocalDescription=function(desc){'
    + 'return origSetLocalDescription.call(inst,desc?scrubDesc(desc):desc);};'
    + 'markNative(inst.setLocalDescription);}'
    + '}catch(_e){}'
    // scrubbed description getters (native getters re-read, then scrub)
    + 'try{'
    + 'var proto2=OrigPC.prototype;'
    + 'function defineScrubbedGetter(name){'
    + 'try{'
    + 'var d=proto2?Object.getOwnPropertyDescriptor(proto2,name):null;'
    + 'if(!d||!d.get){return;}'
    + 'var getter=function(){return scrubDesc(d.get.call(inst));};'
    + 'markNative(getter);'
    + 'Object.defineProperty(inst,name,{configurable:true,enumerable:true,get:getter});'
    + '}catch(_e){}'
    + '}'
    + 'defineScrubbedGetter("localDescription");'
    + 'defineScrubbedGetter("currentLocalDescription");'
    + 'defineScrubbedGetter("pendingLocalDescription");'
    + '}catch(_e){}'
    // getStats(): no local-candidate / non-relay pair / raw ip|address
    + 'try{'
    + 'var origGetStats=inst.getStats;'
    + 'if(typeof origGetStats==="function"){'
    + 'inst.getStats=function(){'
    + 'var p=origGetStats.apply(inst,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(report){'
    + 'try{'
    + 'if(!report||typeof report.forEach!=="function"){return report;}'
    + 'var MapCtor=(win&&win.Map)?win.Map:Map;'
    + 'var filtered=new MapCtor();'
    + 'report.forEach(function(stat,key){'
    + 'try{'
    + 'if(!stat){return;}'
    + 'var t=stat.type;'
    + 'if(t==="local-candidate"){return;}'
    + 'if(t==="candidate-pair"&&stat.candidateType&&stat.candidateType!=="relay"){return;}'
    + 'var clean=stat;'
    + 'if(stat.ip!==undefined||stat.address!==undefined){'
    + 'clean={};'
    + 'for(var k in stat){if(k!=="ip"&&k!=="address"){try{clean[k]=stat[k];}catch(_e2){}}}'
    + '}'
    + 'filtered.set(key,clean);'
    + '}catch(_e){}'
    + '});'
    + 'return filtered;'
    + '}catch(_e){return report;}'
    + '});'
    + '};'
    + 'markNative(inst.getStats);}'
    + '}catch(_e){}'
    + 'return inst;}'
    + 'PatchedPC.prototype=OrigPC.prototype;'
    // ---- P0-APP-4: native prototype hardening ----
    // The instance-level wrappers above are bypassable:
    //   const Native = RTCPeerConnection.prototype.constructor;
    //   RTCPeerConnection.prototype.setConfiguration.call(pc, {policy:'all', …});
    // Patch the NATIVE prototype itself (once per realm) so every route —
    // including `.call`/`.apply` on the prototype — is guarded.
    + 'try{'
    + 'var protoP=OrigPC.prototype;'
    + 'if(protoP&&protoP.__museRtcProtoPatched!==true){'
    + 'try{Object.defineProperty(protoP,"__museRtcProtoPatched",{value:true,enumerable:false,configurable:false,writable:false});}catch(_mp){protoP.__museRtcProtoPatched=true;}'
    // `.constructor` must yield the guarded constructor, never the native one.
    + 'try{Object.defineProperty(protoP,"constructor",{value:PatchedPC,writable:true,configurable:true});}catch(_mc){}'
    + 'function lockRtcConfig(config){'
    + 'var next=config&&typeof config==="object"?Object.assign({},config):{};'
    + 'next.iceServers=[];next.iceTransportPolicy="relay";next.iceCandidatePoolSize=0;'
    + 'return next;'
    + '}'
    + 'function patchProtoMethod(name,factory){'
    + 'try{'
    + 'var orig=protoP[name];'
    + 'if(typeof orig!=="function"){return;}'
    + 'var wrapped=factory(orig);'
    + 'markNative(wrapped);'
    + 'protoP[name]=wrapped;'
    + '}catch(_e){}'
    + '}'
    + 'patchProtoMethod("setConfiguration",function(orig){'
    + 'return function(config){return orig.call(this,lockRtcConfig(config));};'
    + '});'
    + 'patchProtoMethod("createOffer",function(orig){'
    + 'return function(){'
    + 'var p=orig.apply(this,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(desc){return scrubDesc(desc);});'
    + '};'
    + '});'
    + 'patchProtoMethod("createAnswer",function(orig){'
    + 'return function(){'
    + 'var p=orig.apply(this,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(desc){return scrubDesc(desc);});'
    + '};'
    + '});'
    + 'patchProtoMethod("setLocalDescription",function(orig){'
    + 'return function(desc){return orig.call(this,desc?scrubDesc(desc):desc);};'
    + '});'
    + 'patchProtoMethod("getStats",function(orig){'
    + 'return function(){'
    + 'var p=orig.apply(this,arguments);'
    + 'if(!p||typeof p.then!=="function"){return p;}'
    + 'return p.then(function(report){'
    + 'try{'
    + 'if(!report||typeof report.forEach!=="function"){return report;}'
    + 'var MapCtor=(win&&win.Map)?win.Map:Map;'
    + 'var filtered=new MapCtor();'
    + 'report.forEach(function(stat,key){'
    + 'try{'
    + 'if(!stat){return;}'
    + 'var t=stat.type;'
    + 'if(t==="local-candidate"){return;}'
    + 'if(t==="candidate-pair"&&stat.candidateType&&stat.candidateType!=="relay"){return;}'
    + 'var clean=stat;'
    + 'if(stat.ip!==undefined||stat.address!==undefined){'
    + 'clean={};'
    + 'for(var k in stat){if(k!=="ip"&&k!=="address"){try{clean[k]=stat[k];}catch(_e2){}}}'
    + '}'
    + 'filtered.set(key,clean);'
    + '}catch(_e){}'
    + '});'
    + 'return filtered;'
    + '}catch(_e){return report;}'
    + '});'
    + '};'
    + '});'
    + 'function defineProtoGetter(name){'
    + 'try{'
    + 'var d=Object.getOwnPropertyDescriptor(protoP,name);'
    + 'if(!d||!d.get){return;}'
    + 'var getter=function(){return scrubDesc(d.get.call(this));};'
    + 'markNative(getter);'
    + 'Object.defineProperty(protoP,name,{configurable:true,enumerable:true,get:getter});'
    + '}catch(_e){}'
    + '}'
    + 'defineProtoGetter("localDescription");'
    + 'defineProtoGetter("currentLocalDescription");'
    + 'defineProtoGetter("pendingLocalDescription");'
    + '}'
    + '}catch(_e){}'
    // Preserve every static (generateCertificate on ArkWeb) with its native
    // non-enumerable descriptor instead of a plain enumerable assignment.
    + 'try{copyStatics(OrigPC,PatchedPC);}catch(_e){}'
    + 'markNative(PatchedPC);'
    + 'try{Object.defineProperty(PatchedPC,"name",{value:"RTCPeerConnection",enumerable:false});}catch(_e){}'
    + 'return PatchedPC;}'
    + 'try{if(typeof win.RTCPeerConnection!=="undefined"){def(win,"RTCPeerConnection",guardPC(win.RTCPeerConnection));}}catch(_e){}'
    + 'try{if(typeof win.webkitRTCPeerConnection!=="undefined"){def(win,"webkitRTCPeerConnection",guardPC(win.webkitRTCPeerConnection));}}catch(_e){}'
    + 'try{if(typeof win.mozRTCPeerConnection!=="undefined"){def(win,"mozRTCPeerConnection",guardPC(win.mozRTCPeerConnection));}}catch(_e){}'
    + '}'
    + 'try{patchWebRtcOnWindow(window);}catch(_e){}';
}

/**
 * Cross-iframe patch propagation script.
 *
 * Every same-origin child window receives the SAME environment as the top
 * frame: navigator + userAgentData, screen + devicePixelRatio, the full
 * WebRTC shield (`patchWebRtcOnWindow`), and the Date/Intl timezone
 * virtualization. `contentWindow`/`contentDocument` property access is
 * wrapped so any iframe the page touches (including dynamically created
 * ones) is patched on first access. Cross-origin iframes throw on property
 * access; every propagation step is individually try/caught so the getter
 * itself never introduces a new throw.
 */
function buildIframePropagationJs(): string {
  return ''
    + 'try{'
    + 'function applyPatchToWin(win){'
    + 'try{'
    + 'if(!win||win===window){return;}'
    + 'if(win[GUARD]===true){return;}'
    + 'try{Object.defineProperty(win,GUARD,{value:true,enumerable:false,configurable:false,writable:false});}'
    + 'catch(_e){win[GUARD]=true;}'
    // navigator + userAgentData
    + 'try{'
    + 'var nav=win.navigator;'
    + 'if(nav){'
    + 'def(nav,"userAgent",CFG.ua);'
    + 'def(nav,"platform","Linux armv8l");'
    + 'def(nav,"vendor","Google Inc.");'
    + 'def(nav,"language",CFG.locale);'
    + 'def(nav,"languages",Object.freeze(CFG.languages));'
    + 'def(nav,"maxTouchPoints",CFG.maxTouchPoints);'
    + 'def(nav,"hardwareConcurrency",CFG.hardwareConcurrency);'
    + 'def(nav,"deviceMemory",CFG.deviceMemory);'
    + 'def(nav,"webdriver",false);'
    + 'try{def(nav,"userAgentData",UAD);}catch(_e){}'
    + '}'
    + '}catch(_e){}'
    // screen + devicePixelRatio
    + 'try{'
    + 'var scr=win.screen;'
    + 'if(scr){'
    + 'def(scr,"width",CFG.screenWidth);'
    + 'def(scr,"height",CFG.screenHeight);'
    + 'def(scr,"availWidth",CFG.screenWidth);'
    + 'def(scr,"availHeight",CFG.screenHeight);'
    + 'def(scr,"colorDepth",24);'
    + 'def(scr,"pixelDepth",24);'
    + '}'
    + 'def(win,"devicePixelRatio",CFG.devicePixelRatio);'
    + '}catch(_e){}'
    // WebRTC shield (no-op when webrtcProtectionEnabled is false)
    + 'try{if(typeof patchWebRtcOnWindow==="function"){patchWebRtcOnWindow(win);}}catch(_e){}'
    // Date timezone virtualization (copy the already-patched main fns; each
    // wrapper reads the iframe instance through the captured native getTime,
    // which works cross-realm because Date slots are realm-agnostic)
    + 'try{'
    + 'if(win.Date&&win.Date.prototype){'
    // EVERY virtualized Date member is copied — including the local-time
    // getters. A child iframe that only gets getTimezoneOffset/toString still
    // leaks the device wall clock through getHours()/getDate()/getFullYear().
    // The local-time setters are copied too: a child realm that reads
    // persona-zone getters but writes host-zone setters reproduces P1-2.
    + 'var dateNames=["getTimezoneOffset","getFullYear","getYear","getMonth","getDate","getDay","getHours","getMinutes","getSeconds","getMilliseconds","setMilliseconds","setSeconds","setMinutes","setHours","setDate","setMonth","setFullYear","setYear","toDateString","toString","toTimeString","toLocaleString","toLocaleDateString","toLocaleTimeString"];'
    + 'for(var di=0;di<dateNames.length;di++){try{win.Date.prototype[dateNames[di]]=Date.prototype[dateNames[di]];}catch(_e){}}'
    + '}'
    + '}catch(_e){}'
    // Intl.DateTimeFormat virtualization
    + 'try{if(win.Intl&&typeof Intl!=="undefined"&&Intl.DateTimeFormat){win.Intl.DateTimeFormat=Intl.DateTimeFormat;}}catch(_e){}'
    + '}catch(_e){}'
    + '}'
    + 'if(typeof HTMLIFrameElement!=="undefined"&&HTMLIFrameElement.prototype){'
    + 'var origCW=Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype,"contentWindow");'
    + 'if(origCW&&origCW.get){'
    + 'try{Object.defineProperty(HTMLIFrameElement.prototype,"contentWindow",{'
    + 'get:function(){var w=origCW.get.call(this);try{applyPatchToWin(w);}catch(_e){}return w;},'
    + 'configurable:true,enumerable:true});}catch(_e){}'
    + '}'
    + 'var origCD=Object.getOwnPropertyDescriptor(HTMLIFrameElement.prototype,"contentDocument");'
    + 'if(origCD&&origCD.get){'
    + 'try{Object.defineProperty(HTMLIFrameElement.prototype,"contentDocument",{'
    + 'get:function(){var d=origCD.get.call(this);try{if(d&&d.defaultView){applyPatchToWin(d.defaultView);}}catch(_e){}return d;},'
    + 'configurable:true,enumerable:true});}catch(_e){}'
    + '}'
    + '}'
    // window.open() child windows (same-origin / about:blank) never pass
    // through the HTMLIFrameElement getters, so patch the opener itself:
    // every returned child realm receives the same environment before the
    // page can run a WebRTC / Date probe in it.
    + 'try{'
    + 'var origOpen=window.open;'
    + 'if(typeof origOpen==="function"&&window.__museOpenPatched!==true){'
    + 'try{Object.defineProperty(window,"__museOpenPatched",{value:true,enumerable:false,configurable:false,writable:false});}catch(_e){window.__museOpenPatched=true;}'
    + 'var patchedOpen=function(){'
    + 'var child=origOpen.apply(window,arguments);'
    + 'try{applyPatchToWin(child);}catch(_e){}'
    + 'return child;'
    + '};'
    + 'markNative(patchedOpen);'
    + 'def(window,"open",patchedOpen);'
    + '}'
    + '}catch(_e){}'
    + '}catch(_e){}';
}
