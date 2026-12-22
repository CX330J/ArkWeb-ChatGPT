'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');

const constants = fs.readFileSync('entry/src/main/ets/proxy/core/ProxyConstants.ets', 'utf8');
const manager = fs.readFileSync('entry/src/main/ets/proxy/core/ProxyManager.ets', 'utf8');

assert.match(constants, /PRIMARY_PROBE_URL: string = 'https:\/\/1\.1\.1\.1\/cdn-cgi\/trace'/);
assert.match(constants, /FALLBACK_PROBE_URL: string = 'http:\/\/cp\.cloudflare\.com\/generate_204'/);
assert.match(constants, /PROBE_TIMEOUT_MS: number = 6000/);
assert.match(constants, /CHAIN_PROBE_BUDGET_MS: number = 7500/);
assert.match(constants, /BATCH_PROBE_TIMEOUT_MS: number = 5000/);

assert.match(manager, /sharedDeadlineAt\?: number/);
assert.match(manager, /const minimumRemainingMs: number = chained \? 1500 : 800/);
assert.match(manager, /const transitBudget: number = Math\.min\(BATCH_PROBE_TIMEOUT_MS/);
assert.match(manager, /Math\.min\(timeout, remainingBudget\)/);
assert.match(manager, /isProbePlaceholderText/);
assert.match(manager, /routeWallTimes: Map<string, number>/);
assert.match(manager, /private isMobileFastRoute/);
assert.match(manager, /WebEgressGate\.open\(true, this\.snapshot\.mixedPort/);
assert.match(manager, /verifyOptimisticCachedRouteInBackground/);
assert.match(manager, /private prearmPromise: Promise<void> \| null = null/);
assert.match(manager, /private controllerOfflineStreak: number = 0/);
assert.match(manager, /private foregroundKernelHealPending: boolean = false/);

console.log('PASS handoff speed, fail-closed optimistic gate, and recovery contracts');
