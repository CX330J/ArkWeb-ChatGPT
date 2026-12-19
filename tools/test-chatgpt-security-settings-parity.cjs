'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const root = path.join(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8').replace(/\r/g, '');
const transpile = source => ts.transpileModule(source, {
  compilerOptions: {target: ts.ScriptTarget.ES2021}
}).outputText;

const proxySettings = read('proxy/core/ProxySettings.ets');
const portStart = proxySettings.indexOf('function resolveListenerPorts(');
const portEnd = proxySettings.indexOf('\n\n/** User-adjustable auto-probe / auto-switch schedule. */', portStart);
assert.ok(portStart >= 0 && portEnd > portStart, 'resolveListenerPorts is present');
const resolveListenerPorts = Function('DEFAULT_MIXED_PORT', 'DEFAULT_CONTROLLER_PORT',
  transpile(proxySettings.slice(portStart, portEnd) + '\nreturn resolveListenerPorts;'))(17892, 19092);
const ports = () => ({mixedPort: 0, controllerPort: 0});
let snapshot = ports();
resolveListenerPorts(snapshot, 1, 65535);
assert.deepEqual(snapshot, {mixedPort: 1, controllerPort: 65535});
snapshot = ports();
resolveListenerPorts(snapshot, 0, 70000);
assert.deepEqual(snapshot, {mixedPort: 17892, controllerPort: 19092});
snapshot = ports();
resolveListenerPorts(snapshot, 19092, 19092);
assert.deepEqual(snapshot, {mixedPort: 17892, controllerPort: 19092},
  'colliding listeners reset to the two defaults');
assert.match(proxySettings, /resolveListenerPorts\(snap, prefs\.getNumber\(KEY_MIXED_PORT/,
  'loadAll resolves persisted listener ports');
assert.match(proxySettings, /resolveListenerPorts\(this\.cached, mixedPort > 0/,
  'savePorts resolves imported/editor listener ports');
const capsuleImport = read('core/backup/CapsuleBackupService.ets');
assert.match(capsuleImport, /resolveListenerPorts\(ports, ports\.mixedPort, ports\.controllerPort\)/,
  'capsule restore normalizes listener ports before writing preferences');
assert.match(capsuleImport, /item\.id === 'mixedPort'/);
assert.match(capsuleImport, /item\.id === 'controllerPort'/);

const capsuleService = read('core/backup/CapsuleBackupService.ets');
const transferStart = capsuleService.indexOf('async function transferLandingCredentials(');
const transferEnd = capsuleService.indexOf('\n\nasync function transferSecret(', transferStart);
assert.ok(transferStart >= 0 && transferEnd > transferStart, 'transferLandingCredentials is present');
const transferLandingCredentials = Function('invalidCapsule', 'transferSecret',
  transpile(capsuleService.slice(transferStart, transferEnd) + '\nreturn transferLandingCredentials;'))(
  () => new Error('备份格式无效或版本暂不支持'), async value => value);

(async () => {
  await transferLandingCredentials({value: '{not-json'}, false).then(
    () => assert.fail('bad chain JSON must be rejected'),
    error => {
      assert.equal(error.message, '备份格式无效或版本暂不支持');
      assert.notEqual(error.name, 'SyntaxError');
    });
  assert.match(capsuleService, /catch \(err\) \{\s*throw invalidCapsule\(\);\s*\}/,
    'bad landing JSON is converted to a clean capsule error');
  console.log('PASS OAuth gate/cache coverage is paired with listener bounds/collision and capsule JSON error coverage');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
