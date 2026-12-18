/**
 * ProxyConstants.ets — Phase 1C shared constants for the proxy base runtime.
 *
 * All ports / URLs / timeouts live here so no module hardcodes them.
 *
 * Ports are deliberately distinct from ArkWeb-Muse (17890/19090) so both
 * apps can run simultaneously on the same phone without a local port clash.
 */

/**
 * Primary connectivity probe: a REAL request to `chatgpt.com`'s edge.
 *
 * `favicon.ico` is a tiny static asset that answers HEAD 200 without a
 * redirect, so probing it through mihomo's `/proxies/<name>/delay?url=...`
 * (called WITHOUT `expected=`; any HTTP response then counts as alive)
 * measures the exact TCP + TLS + HTTP TTFB of the path the app actually
 * browses. Ranking candidates on the real ChatGPT edge avoids the
 * slow-peering nodes that Google/Cloudflare probes cannot see.
 */
export const PRIMARY_PROBE_URL: string = 'https://chatgpt.com/favicon.ico';

/**
 * Fast neutral fallback probe (`generate_204`, no body, globally CDN-fronted).
 *
 * Used whenever the chatgpt.com primary probe fails (edge hiccup, rate limit,
 * blocked route). Keeps auto-select and sticky health ranking fail-closed on
 * an independent endpoint instead of treating an edge wobble as a dead
 * transit node.
 */
export const FALLBACK_PROBE_URL: string = 'https://www.gstatic.com/generate_204';

/** Default bounded controller probe timeout; batch scans use a shared round budget. */
export const PROBE_TIMEOUT_MS: number = 1800;
/** Fast shortlist pre-screen budget. A proof probe uses its remaining wall budget. */
export const FAST_PROBE_TIMEOUT_MS: number = 1200;
/** Total single-node budget for a manual scan, including its optional fallback URL. */
export const ONE_HOP_PROBE_ROUND_BUDGET_MS: number = 1800;
export const TWO_HOP_PROBE_ROUND_BUDGET_MS: number = 2800;
/** Socket slack over Mihomo's own timeout; kept inside a shared deadline. */
export const PROBE_READ_TIMEOUT_PAD_MS: number = 150;

/** Default local mixed (HTTP + SOCKS5) inbound port of the mihomo core. */
export const DEFAULT_MIXED_PORT: number = 17892;

/** Default external-controller (REST API) port bound to 127.0.0.1. */
export const DEFAULT_CONTROLLER_PORT: number = 19092;

/**
 * Default chained-mode candidate pool size. 60 slots spread across every
 * imported airport gives the sticky controller a deep, multi-provider
 * near-first rotation instead of a tiny 5-node hot spot.
 */
export const DEFAULT_CANDIDATE_POOL_SIZE: number = 60;

/**
 * Default cap of chained candidates admitted per shared transit host. Four
 * slots per host keeps one airport from monopolising the 60-slot pool while
 * still allowing its distinct ports/regions to participate.
 */
export const DEFAULT_MAX_SLOTS_PER_HOST: number = 4;

/** Legacy tiny pool size persisted by earlier builds (migrated to 60). */
export const LEGACY_CANDIDATE_POOL_SIZE: number = 5;

/** Legacy per-host cap persisted by earlier builds (migrated to 4). */
export const LEGACY_MAX_SLOTS_PER_HOST: number = 2;
