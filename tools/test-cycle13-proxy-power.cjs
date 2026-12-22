'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const manager = fs.readFileSync(path.join(root, 'entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
const hub = fs.readFileSync(path.join(root, 'entry/src/main/ets/ui/hub/ControlHubSheet.ets'), 'utf8');
const proxyTab = fs.readFileSync(path.join(root, 'entry/src/main/ets/ui/proxy/ProxyTabView.ets'), 'utf8');

assert.match(manager, /ensureStandbyProbeKernelReady\(\): Promise<boolean> \{\s*if \(this\.shutDown \|\| !this\.appForeground \|\| this\.poolTasksStopped\)/);
assert.match(manager, /if \(!foreground\) \{[\s\S]{0,300}this\.stopStandbyProbeKernel\(\)/);
assert.match(manager, /if \(!this\.appForeground\) \{ return; \}\s*const effectiveDelayMs: number = delayMs/);
assert.match(manager, /this\.clearPostBootSilentWarmup\(\)/);
assert.match(manager, /this\.shutDown \|\| this\.poolTasksStopped \|\| generation !== this\.lifecycleGeneration[\s\S]{0,100}this\.state !== ProxyRuntimeState\.RUNNING/);
assert.match(manager, /schedulePostBootPoolReplenish\(this\.lifecycleGeneration\)/);
assert.match(manager, /const flight: Promise<void> = this\.stickyTick\(\);[\s\S]{0,300}flight\.then\(\(\): void => \{[\s\S]{0,200}this\.state !== ProxyRuntimeState\.RUNNING[\s\S]{0,100}this\.stopStickyHeartbeat\(\)/);
assert.match(manager, /if \(this\.shutDown \|\| this\.poolTasksStopped \|\| this\.state !== ProxyRuntimeState\.RUNNING\) \{\s*this\.stopStickyHeartbeat\(\)/);
assert.match(manager, /if \(!this\.appForeground\) \{ this\.persistValidatedPool\(\); return; \}/);
assert.match(manager, /this\.shutDown \|\| this\.poolTasksStopped \|\| !this\.appForeground \|\| generation !== this\.lifecycleGeneration/);
assert.match(hub, /if \(this\.pendingVisitedAccounts\) \{\s*this\.pendingVisitedAccounts = false;\s*this\.visitedAccounts = true;/);
assert.match(hub, /if \(this\.pendingVisitedProxy\) \{\s*this\.pendingVisitedProxy = false;\s*this\.visitedProxy = true;/);
assert.match(hub, /if \(this\.pendingVisitedAdvanced\) \{\s*this\.pendingVisitedAdvanced = false;\s*this\.visitedAdvanced = true;/);
assert.match(hub, /private setUpdateDrawerOpen\(open: boolean\): void \{\s*if \(this\.updateDrawerOpen !== open\)/);
assert.doesNotMatch(hub, /this\.updateDrawerOpen = (?:true|false);/);
assert.ok(proxyTab.includes('export struct ProxyTabView'));
assert.doesNotMatch(proxyTab, /export function (?:modeLabel|heroModeColor|heroModePillBackground)\(/);

console.log('Cycle 13 proxy power/hub invariants passed.');
