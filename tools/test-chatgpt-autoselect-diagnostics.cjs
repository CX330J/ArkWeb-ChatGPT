'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, ts };', file);
const { root, ts } = harness.exports;
const { ProxyRuntimeState } = require(path.join(root, 'contracts/ProxyContracts.ets'));
const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8').replace(/\r/g, '');
const method = source.match(/^  async runSmartAutoSelect\(\): Promise<void> \{[\s\S]*?^  }/m)[0];
const js = ts.transpileModule('class Coordinator {\n' + method + '\n}',
  { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
const Coordinator = new Function('ProxyRuntimeState', js + '\nreturn Coordinator;')(ProxyRuntimeState);

async function invoke(run, lastError = '', selectedNode = 'old-node') {
  const messages = [];
  const snapshot = { state: ProxyRuntimeState.RUNNING, activeNode: selectedNode,
    activeDelayMs: 120, lastError };
  const manager = {
    isAutoSelecting: () => false,
    async runAutoSelect() {
      const ok = await run(snapshot);
      return ok;
    },
    getSnapshot: () => snapshot
  };
  const coordinator = Object.assign(new Coordinator(), {
    disposed: false, pageVisible: true, screeningActive: false, batchTesting: false,
    autoSelecting: false, proxySnapshot: snapshot, proxyManager: manager,
    refreshProxyData() { this.proxySnapshot = manager.getSnapshot(); },
    publish() {}, toast(message) { messages.push(message); }
  });
  await coordinator.runSmartAutoSelect();
  return messages;
}

(async () => {
  const switchingFailure = await invoke(async snapshot => {
    snapshot.lastError = '出口复验失败，已恢复原节点';
    return false;
  });
  assert.match(switchingFailure[0], /出口复验失败，已恢复原节点/);

  const noBetterNode = await invoke(async () => true);
  assert.match(noBetterNode[0], /当前出口仍然可用/);
  assert.match(noBetterNode[0], /切换阈值/);

  const successfulSwitch = await invoke(async snapshot => {
    snapshot.activeNode = 'better-node';
    snapshot.activeDelayMs = 80;
    return true;
  });
  assert.match(successfulSwitch[0], /better-node/);

  console.log('PASS manual auto-select reports route diagnostics, incumbent retention, and successful upgrades');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
