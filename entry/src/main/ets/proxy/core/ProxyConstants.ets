/**
 * ProxyConstants.ets — Phase 1C shared constants for the proxy base runtime.
 *
 * All ports / URLs / timeouts live here so no module hardcodes them.
 *
 * Ports are deliberately distinct from ArkWeb-Muse (17890/19090) so both
 * apps can run simultaneously on the same phone without a local port clash.
 */

/** Literal-IP HTTPS probe avoids fake-IP DNS on Wi-Fi routers. */
export const PRIMARY_PROBE_URL: string = 'https://1.1.1.1/cdn-cgi/trace';

/** Independent HTTP fallback avoids a second DNS/TLS dependency. */
export const FALLBACK_PROBE_URL: string = 'http://cp.cloudflare.com/generate_204';

/** Fresh native HTTPS proof; never reuses controller delay results or a cached response. */
export const WEB_ROUTE_PROOF_URL: string = 'https://1.1.1.1/cdn-cgi/trace';

/** Default bounded controller probe timeout; batch scans use a shared round budget. */
export const PROBE_TIMEOUT_MS: number = 6000;
/** Whole two-hop transit-plus-landing probe budget. */
export const CHAIN_PROBE_BUDGET_MS: number = 7500;
/** Transit gate and batch screening budget. */
export const BATCH_PROBE_TIMEOUT_MS: number = 5000;
/** Fast shortlist pre-screen budget. A proof probe uses its remaining wall budget. */
export const FAST_PROBE_TIMEOUT_MS: number = 1200;
/** Total manual single-node or batch-node budget, including optional fallback URL. */
export const MANUAL_PROBE_TIMEOUT_MS: number = 5000;
/** Socket slack over Mihomo's own timeout; kept inside a shared deadline. */
export const PROBE_READ_TIMEOUT_PAD_MS: number = 600;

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
