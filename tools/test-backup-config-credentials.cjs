/* P2-3 regression: system backup must not export plaintext proxy credentials.
 *
 * The app writes subscription YAML (node passwords / UUIDs) and the generated
 * mihomo config (controller secret + node credentials) in plaintext under
 * filesDir. A system / cloud / PC backup would copy them off the device and
 * bypass the PBKDF2-protected capsule export. The backup extension registered
 * in module.json5 must therefore point at a profile that disables backup.
 *
 * Usage: node tools/test-backup-config-credentials.cjs
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const entry = path.resolve(__dirname, '../entry/src/main');
const read = relative => fs.readFileSync(path.join(entry, relative), 'utf8');

const moduleJson = read('module.json5');
const backupAbility = moduleJson.match(/\{[^{}]*"type":\s*"backup"[^{}]*"metadata":\s*\[\s*\{([^{}]*)\}/);
assert.ok(backupAbility, 'module.json5 registers the backup extension with metadata');
const resource = backupAbility[1].match(/"resource":\s*"\$profile:([A-Za-z0-9_]+)"/);
assert.ok(resource, 'backup extension metadata names a profile resource');
assert.match(backupAbility[1], /"name":\s*"ohos\.extension\.backup"/);

const profilePath = 'resources/base/profile/' + resource[1] + '.json';
const config = JSON.parse(read(profilePath));
assert.equal(config.allowToBackupRestore, false,
  profilePath + ' must disable system backup while plaintext proxy credentials live in filesDir');
for (const key of ['includes', 'excludes']) {
  assert.equal(Object.hasOwn(config, key), false,
    profilePath + ' must not list ' + key + ' while backup is disabled');
}

// The plaintext stores that make the opt-out necessary. If they move into
// HUKS-encrypted storage, revisit this test before re-enabling backup.
assert.match(read('ets/proxy/subscription/Subscriptions.ets'),
  /return this\.filesDir \+ '\/' \+ SUB_DIR \+ '\/' \+ id \+ '\.yaml';/);
assert.match(read('ets/proxy/core/ProxyManager.ets'), /const ACTIVE_CONFIG_FILENAME: string = '\/mihomo_active\.yaml';/);

console.log('Backup config credentials: 3 checks passed.');
