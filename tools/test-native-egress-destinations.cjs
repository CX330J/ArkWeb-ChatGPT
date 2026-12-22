// Run the actual gate, parser, relay and route barriers against local fixtures.
// WSL supplies a POSIX host compiler on Windows; no hdc/device access is used.
const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const root = path.resolve(__dirname, '..');
const native = path.join(root, 'entry/src/main/cpp');
const source = fs.readFileSync(path.join(native, 'web_egress_gate.cpp'), 'utf8').replace(/\r\n/g, '\n');
const start = source.indexOf('bool AllowOutbound(const Route &route, bool refreshNetwork)\n{');
assert.ok(start >= 0, 'production AllowOutbound definition must exist');
const outbound = source.slice(start, source.indexOf('\nbool SendAll(', start));
assert.equal(crypto.createHash('sha256').update(outbound).digest('hex'),
  'e74ced49d04e0f709538e438bea9460607f37882ae8f79a9bc79bc18f23fdb33',
  'P2-6 AllowOutbound must remain identical to the audited 9fa9a2a baseline');
const serve = source.slice(source.indexOf('void Serve('), source.indexOf('struct RelayJob'));
assert.ok(serve.indexOf('!DirectRequest(') < serve.indexOf('upstream = Connect('),
  'validate the client target before either direct or proxy dial');
assert.match(serve, /if \(forbidden\)\s*\{\s*SendForbidden\(client, route\)/);
assert.match(serve, /shutdown\(client, SHUT_WR\)[\s\S]*?DrainClientInput\(client\)/,
  'finished responses half-close the browser side and boundedly drain pending upload bytes');
assert.doesNotMatch(source, /SO_PEERCRED|Proxy-Authorization:/);
const relayStart = source.indexOf('bool Relay(');
const relay = source.slice(relayStart, source.indexOf('\nvoid DrainClientInput(', relayStart));
const relayPoll = relay.indexOf('const int count = poll(pending, 2, timeout);');
assert.ok(relayPoll >= 0, 'production Relay must poll both stream directions');
assert.doesNotMatch(relay.slice(0, relayPoll), /remaining\s*<=\s*0/,
  'an expired idle deadline must not cut the stream before a readiness poll');
assert.match(relay, /remaining > 0 \? static_cast<int>\(std::min<int64_t>\(remaining, INT_MAX\)\) : 0/);
assert.match(relay, /if \(count == 0\) \{\s*if \(NowMs\(\) < idleDeadline\) \{\s*continue;/,
  'only an empty poll at an expired deadline can trigger idle handling');
const directLiveness = source.slice(source.indexOf('void ConfigureDirectSocketLiveness('),
  source.indexOf('\nvoid CloseSocket(', source.indexOf('void ConfigureDirectSocketLiveness(')));
for (const option of ['SO_KEEPALIVE', 'TCP_KEEPIDLE', 'TCP_KEEPINTVL', 'TCP_KEEPCNT', 'TCP_USER_TIMEOUT']) {
  assert.match(directLiveness,
    new RegExp(`#ifdef ${option}[\\s\\S]*?setsockopt\\([^\\n]*${option}`), `${option} is guarded and configured`);
}
assert.match(directLiveness, /keepIdleSeconds = 30/);
assert.match(directLiveness, /keepIntervalSeconds = 10/);
assert.match(directLiveness, /keepCount = 3/);
assert.match(directLiveness, /userTimeoutMs = 30000/);
const dialAddresses = source.slice(source.indexOf('int DialAddresses('), source.indexOf('\nint Connect('));
assert.match(dialAddresses, /route\.upstreamPort == 0\)\s*\{\s*ConfigureDirectSocketLiveness\(fd\);/,
  'TCP liveness tuning applies only to direct-mode upstream sockets');
assert.match(dialAddresses, /if \(!sawDialable && pending\.count == 0\)\s*\{\s*TraceIo\(route, IoStage::DNS, EACCES\);/,
  'an empty filtered DNS result must record DNS/EACCES before any socket is opened');
console.log('PASS native contract and unchanged P2-6 AllowOutbound');

const windows = process.platform === 'win32';
const compiler = process.env.CXX || 'g++';
let wsl = false;
let probe = spawnSync(compiler, ['--version'], { encoding: 'utf8', timeout: 15000 });
if ((probe.error || probe.status !== 0) && windows && !process.env.CXX) {
  probe = spawnSync('wsl.exe', ['--exec', 'g++', '--version'], { encoding: 'utf8', timeout: 60000 });
  wsl = !probe.error && probe.status === 0;
}
assert.ok(!probe.error && probe.status === 0, 'native regression requires a POSIX C++17 compiler (or WSL g++)');

function hostPath(file) {
  return wsl ? file.replace(/^([A-Za-z]):[\\/]/, (_, drive) => `/mnt/${drive.toLowerCase()}/`)
    .replace(/\\/g, '/') : file;
}
function run(command, args, timeout) {
  return spawnSync(wsl ? 'wsl.exe' : command, wsl ? ['--exec', command, ...args] : args,
    { encoding: 'utf8', timeout, maxBuffer: 4 * 1024 * 1024 });
}
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'arkweb-new9-'));
try {
  const executable = hostPath(path.join(temp, 'gate-test'));
  const args = ['-std=c++17', '-O1', '-pthread', '-Wall', '-Wextra', '-Werror', '-I', hostPath(native),
    '-DMUSE_WEB_EGRESS_TEST_DNS', '-DMUSE_WEB_EGRESS_TEST_FAULTS',
    hostPath(path.join(__dirname, 'test-web-egress-native.cpp')),
    hostPath(path.join(native, 'web_egress_gate.cpp')),
    '-Wl,--wrap=getaddrinfo,--wrap=freeaddrinfo,--wrap=socket,--wrap=pthread_create,--wrap=poll,--wrap=accept',
    '-o', executable];
  const build = run(wsl ? 'g++' : compiler, args, 60000);
  assert.equal(build.status, 0, build.error?.message || build.stderr || build.stdout);
  const result = run(executable, [], 180000);
  assert.equal(result.status, 0, result.error?.message || result.stderr + result.stdout);
  const passes = (result.stdout.match(/^PASS /gm) || []).length;
  assert.ok(passes > 600, 'destination table and existing relay/route tests must all execute');
  assert.match(result.stdout, /Native loopback gate tests passed\./);
  console.log(`PASS default native gate: ${passes} assertions, 0 FAIL (including DNS and syscall fault injection)`);

  const policyExecutable = hostPath(path.join(temp, 'gate-policy-test'));
  const policyArgs = ['-std=c++17', '-O1', '-pthread', '-Wall', '-Wextra', '-Werror',
    '-Wno-unused-parameter', '-Wno-unused-function', '-Wno-unused-value', '-I', hostPath(native),
    '-DMUSE_OHOS_NETWORK_BINDING=1', '-DMUSE_WEB_EGRESS_TEST_PRODUCTION_POLICY',
    '-DMUSE_WEB_EGRESS_TEST_OHOS_STUBS',
    hostPath(path.join(__dirname, 'test-web-egress-native.cpp')),
    hostPath(path.join(native, 'web_egress_gate.cpp')), '-o', policyExecutable];
  const policyBuild = run(wsl ? 'g++' : compiler, policyArgs, 60000);
  assert.equal(policyBuild.status, 0, policyBuild.error?.message || policyBuild.stderr || policyBuild.stdout);
  const policyResult = run(policyExecutable, [], 180000);
  assert.equal(policyResult.status, 0, policyResult.error?.message || policyResult.stderr + policyResult.stdout);
  const policyPasses = (policyResult.stdout.match(/^PASS /gm) || []).length;
  assert.ok(policyPasses >= 8, 'production-policy literal destination checks must all execute');
  console.log(`PASS MUSE_OHOS_NETWORK_BINDING=1 production-policy native gate: ${policyPasses} assertions, 0 FAIL`);
} finally {
  fs.rmSync(temp, { recursive: true, force: true });
}
