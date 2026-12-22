'use strict';

const assert = require('node:assert/strict');
const childProcess = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const read = (rel) => fs.readFileSync(path.join(root, rel), 'utf8').replace(/\r\n/g, '\n');
const patchScript = path.join(root, 'tools/mihomo/patch_embed_config_update.py');
const buildScript = read('tools/mihomo/build-ohos.ps1');
const coreEntry = read('tools/mihomo/cshared_main.go');
const routeStop = read('tools/mihomo/route_stop.go');

const ROUTER = `func configRouter() http.Handler {
\tr := chi.NewRouter()
\tr.Get("/", getConfigs)
\tif !embedMode { // disallow update/patch configs in embed mode
\t\tr.Put("/", updateConfigs)
\t\tr.Post("/geo", updateGeoDatabases)
\t\tr.Patch("/", patchConfigs)
\t}
\treturn r
}
`;
const UPDATE = `func updateConfigs(w http.ResponseWriter, r *http.Request) {
\tvar cfg *config.Config
\tvar err error
\tforce := r.URL.Query().Get("force") == "true"
\texecutor.ApplyConfig(cfg, force)
\trender.NoContent(w, r)
}
`;

const run = (dir) => childProcess.execFileSync('python', [patchScript, dir], { cwd: root, stdio: 'pipe' });

const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'mihomo-embed-put-'));
try {
  const routeDir = path.join(temp, 'hub', 'route');
  fs.mkdirSync(routeDir, { recursive: true });
  const routeFile = path.join(routeDir, 'configs.go');
  fs.writeFileSync(routeFile, `package route\n\n${ROUTER}\n${UPDATE}`, 'utf8');
  run(temp);
  const patched = fs.readFileSync(routeFile, 'utf8');
  assert.match(patched, /r\.Get\("\/", getConfigs\)\s*r\.Put\("\/", updateConfigs\)\s*if !embedMode/);
  assert.match(patched, /if !embedMode[\s\S]*?r\.Post\("\/geo", updateGeoDatabases\)[\s\S]*?r\.Patch\("\/", patchConfigs\)/);
  assert.equal((patched.match(/r\.Put\("\/", updateConfigs\)/g) || []).length, 1);
  assert.doesNotMatch(patched, /executor\.ApplyConfig\(/, 'PUT never calls ApplyConfig directly');
  assert.match(patched, /if err = applyControllerConfig\(r, cfg, force\); err != nil \{[\s\S]*?StatusServiceUnavailable/,
    'PUT goes through the lifecycle-guarded applier and reports rejection');
  run(temp);
  assert.equal(fs.readFileSync(routeFile, 'utf8'), patched, 'patch is idempotent');

  // Opening the PUT route without the guard would reintroduce the Stop race,
  // so a source that only matches the router half must be rejected untouched.
  const routerOnly = `package route\n\n${ROUTER}`;
  fs.writeFileSync(routeFile, routerOnly, 'utf8');
  assert.throws(() => run(temp));
  assert.equal(fs.readFileSync(routeFile, 'utf8'), routerOnly, 'partial upstream match is left unchanged');

  fs.writeFileSync(routeFile, 'package route\nfunc configRouter() {}\n', 'utf8');
  assert.throws(() => run(temp));
  assert.equal(fs.readFileSync(routeFile, 'utf8'), 'package route\nfunc configRouter() {}\n',
    'unexpected upstream structure is left unchanged');

  assert.match(buildScript, /patch_embed_config_update\.py/);
  assert.match(coreEntry, /route\.SetEmbedMode\(true\)/);
  assert.match(coreEntry, /route\.SetEmbedConfigApplier\(applyControllerConfig\)/, 'host registers the applier');
  const applier = coreEntry.slice(coreEntry.indexOf('func applyControllerConfig('));
  assert.match(applier, /^func applyControllerConfig\([\s\S]*?lifecycleMu\.Lock\(\)[\s\S]*?!isRunning \|\| !current\(\)[\s\S]*?executor\.ApplyConfig\(cfg, force\)/,
    'config reload runs under lifecycleMu and only for the live controller generation');
  assert.match(routeStop, /if embedMode \{\s*return errEmbedConfigNoApplier/, 'embed mode fails closed without an applier');
} finally {
  fs.rmSync(temp, { recursive: true, force: true });
}

console.log('PASS embedded Mihomo exposes one lifecycle-guarded config PUT and keeps other embed restrictions');
