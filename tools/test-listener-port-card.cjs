'use strict';
const assert = require('node:assert/strict');
const path = require('node:path');
const fs = require('node:fs');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.join(__dirname, '../entry/src/main/ets/ui/hub');
const card = fs.readFileSync(path.join(root, 'ListenerPortCard.ets'), 'utf8');
const panel = fs.readFileSync(path.join(root, 'CapsuleBackupPanel.ets'), 'utf8');
assert.match(panel, /this\.backupRow\(\)[\s\S]*ListenerPortCard\(\{ isDark: this\.isDark \}\)[\s\S]*this\.diagnosticsCard\(\)/);
assert.match(card, /@StorageProp\(LISTENER_STATUS\) @Watch\('syncStatus'\)/);
assert.match(card, /this\.portField\('代理端口', true\)[\s\S]*this\.portField\('控制端口', false\)/);
assert.match(card, /TextInput\(\{ text: inbound \? this\.mixed : this\.control/);
assert.match(card, /\.transition\(dropdownExpandTransition\(\)\)/);
assert.match(card, /this\.fill\(defaultListeners\(\)\)/);
const methods = ['save', 'fill', 'summary', 'note', 'syncStatus', 'aboutToDisappear'].map(name => {
  const i = card.search(new RegExp('^  (?:private )?(?:async )?' + name + '\\(', 'm'));
  assert.ok(i >= 0, name);
  return card.slice(i, card.indexOf('\n  }', i) + 4);
});
const js = ts.transpileModule('class View {\n' + methods.join('\n') + '\n} return View;',
  {compilerOptions: {target:ts.ScriptTarget.ES2021}}).outputText;
const initial = {mixedPort: 30010, controllerPort: 30011};
const view = {selected: initial, verified: true, changed: false, problem: ''};
const state = {view: () => view};
const Model = Function('CoreServices','proxyListeners','validListeners','bundleManager',js)(
  {prefs: {}}, state, p => p.mixedPort > 0 && p.mixedPort < 65536 && p.controllerPort > 0 &&
    p.controllerPort < 65536 && p.mixedPort !== p.controllerPort,
  {getBundleInfoForSelfSync: () => ({name:'local.test'}),BundleFlag:{}});
let choices = 0, saves = 0, restarts = 0, choice = 0;
const host = {getApplicationContext: () => ({restartApp(want) {
  assert.equal(want.bundleName,'local.test'); assert.equal(want.abilityName,'EntryAbility'); restarts++;
}})};
const make = () => Object.assign(new Model(), {lifecycleEpoch: 1, disposed:false, dirty:true,
  palette: () => ({}), view, mixed:'30120', control:'30121',
  getUIContext: () => ({getHostContext: () => host, getPromptAction: () => ({
    async showDialog() { choices++; return {index:choice}; }
  })})});
(async () => {
  const a = make();
  state.stage = async (_,p) => { saves++; view.pending = p; };
  a.mixed = a.control;
  await a.save(); assert.equal(choices,0); assert.match(a.feedback,/不同/);
  a.mixed = '30120';
  await a.save(); assert.equal(saves,0);
  choice = 1;
  const dismissed = make();
  const late = dismissed.save(); dismissed.aboutToDisappear(); await late;
  assert.equal(saves,0);
  state.stage = async () => { throw Error('代理端口已被占用'); };
  await a.save(); assert.match(a.feedback,/代理端口已被占用/); assert.equal(restarts,0);
  let release;
  state.stage = (_,p) => new Promise(resolve => {
    saves++; release = () => { view.pending = p; resolve(); };
  });
  const pending = a.save();
  await Promise.resolve();
  await a.save();
  assert.equal(saves,1); assert.equal(restarts,0);
  release(); await pending;
  assert.equal(restarts,1);
  assert.match(a.summary(),/30010.*30011/);
  assert.match(a.note(),/待重启.*30120.*30121/);
  const b = make();
  const wait = b.save();
  await Promise.resolve();
  b.aboutToDisappear(); release(); await wait;
  assert.equal(restarts,1, 'a detached view must not restart the app');
  console.log('PASS ports UI, confirmation, duplicate taps, conflict, durable save and late teardown');
})().catch(err => {console.error(err);process.exitCode=1;});
