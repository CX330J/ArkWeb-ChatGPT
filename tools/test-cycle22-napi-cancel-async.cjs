'use strict';

// Run with Node headers and a host C++17 compiler (CXX) to exercise the real
// N-API callbacks. Only the platform bindings and Go kernel are test doubles.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { setTimeout: delay } = require('node:timers/promises');
const root = path.resolve(__dirname, '../entry/src/main/cpp');

function checkContract() {
  const cpp = fs.readFileSync(path.join(root, 'napi_init.cpp'), 'utf8');
  for (const name of ['coreStart', 'coreStop', 'coreStatus', 'normalizeSubscription',
    'coreCancelStart', 'coreStopAsync', 'coreStatusAsync', 'normalizeSubscriptionAsync']) {
    const callback = name[0].toUpperCase() + name.slice(1);
    assert.ok(cpp.includes(`{"${name}", nullptr, ${callback},`), name);
  }
  assert.match(cpp, /generation = \+\+g_startGeneration/);
  assert.match(cpp, /g_startPending == this && generation == g_startGeneration/);
  assert.match(cpp, /void CompleteStart[\s\S]*?if \(current\) \{\s*g_startPending = nullptr/);
  assert.match(cpp, /g_stopRequested = true;[\s\S]*?g_startPending = nullptr/);
  assert.match(cpp, /napi_cancel_async_work\(env, work\)/);
  assert.match(cpp, /bool QueueWork[\s\S]*?napi_create_async_work[\s\S]*?napi_queue_async_work/);
  for (const op of ['Start', 'Stop', 'Status', 'Normalize']) {
    assert.match(cpp, new RegExp(`QueueWork\\(env, [^\\n]*Execute${op}, Complete${op}\\)`));
    const worker = cpp.match(new RegExp(`void Execute${op}\\([^]*?\\n\\}`))[0];
    assert.doesNotMatch(worker, /napi_\w+\(/, `${op} worker accessed JS`);
  }

  // The package resolves to libmihomo. Include the requested libentry
  // augmentation and type-check both entry points against the same contract.
  const ts = require(process.env.TYPESCRIPT_MODULE ||
    'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
  const file = path.join(root, 'types/cycle22.ts');
  const options = { strict: true, noEmit: true, types: [], target: ts.ScriptTarget.ES2021,
    moduleResolution: ts.ModuleResolutionKind.NodeJs };
  const host = ts.createCompilerHost(options);
  const read = host.readFile;
  host.readFile = name => path.resolve(name) !== file ? read(name) : `
    import bridge, { CoreOpResult, CoreStatusResult } from './libentry/Index';
    import existing from './libmihomo';
    const start: Promise<CoreOpResult> = bridge.coreStart('config');
    const cancel: CoreOpResult = bridge.coreCancelStart();
    const stop: CoreOpResult = bridge.coreStop();
    const stopped: Promise<CoreOpResult> = existing.coreStopAsync();
    const state: CoreStatusResult = existing.coreStatus();
    const queried: Promise<CoreStatusResult> = bridge.coreStatusAsync();
    const parsed: string = bridge.normalizeSubscription('{}');
    const asyncParsed: Promise<string> = bridge.normalizeSubscriptionAsync('{}');
    const port: number = bridge.webEgressPort();
  `;
  const program = ts.createProgram([file], options, host);
  const errors = ts.getPreEmitDiagnostics(program);
  assert.equal(errors.length, 0, ts.formatDiagnostics(errors, host));
  console.log('PASS native exports, generation ownership, async workers and declaration compatibility');
}

const fixture = String.raw`
#include <atomic>
#include <thread>
#include <cstring>
#include <node_api.h>
bool failQueue = false;
napi_status TestQueue(napi_env env, napi_async_work work) {
    if (!failQueue) return napi_queue_async_work(env, work);
    failQueue = false;
    return napi_generic_failure;
}
#define napi_queue_async_work TestQueue
#define napi_module_register(module) ((void)0)
#include "napi_init.cpp"

namespace muse {
int EnsureWebEgressGate() { return 0; }
void BlockWebEgressGate(bool) {}
bool OpenWebEgressGate(int, int) { return false; }
}

std::atomic<int> gate{0}, inits{0}, starts{0}, stops{0}, reads{0}, parses{0};
std::atomic<int> running{0}, active{0}, overlaps{0}, strings{0};
void Enter(int id, std::atomic<int> &counter) {
    if (id != 5 && active.fetch_add(1) != 0) ++overlaps;
    ++counter;
    while (gate == id) std::this_thread::sleep_for(std::chrono::milliseconds(1));
    if (id != 5) --active;
}
char *Copy(const char *text) {
    ++strings;
    return std::strcpy(new char[std::strlen(text) + 1], text);
}
napi_value Control(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value arg = nullptr;
    napi_get_cb_info(env, info, &argc, &arg, nullptr, nullptr);
    int32_t command = -1;
    if (argc) napi_get_value_int32(env, arg, &command);
    if (command == 9) {
        g_core.handle = &g_core;
        g_core.libPath = "fake.so";
        g_core.fnInit = [](const char *) { Enter(1, inits); return 0; };
        g_core.fnStart = []() { Enter(2, starts); running = 1; return 0; };
        g_core.fnStop = []() { Enter(3, stops); running = 0; return 0; };
        g_core.fnIsRunning = []() { Enter(4, reads); return running.load(); };
        g_core.fnNormalize = [](const char *input) { Enter(5, parses); return Copy(input); };
        g_core.fnVersion = []() { return Copy("v1"); };
        g_core.fnLastError = []() { return Copy(""); };
        g_core.fnFree = [](char *s) { delete[] s; --strings; };
    } else if (command == 8) {
        failQueue = true;
    } else if (command >= 0) {
        gate = command;
    }
    ResultBuilder result(env);
    result.SetInt("inits", inits);
    result.SetInt("starts", starts);
    result.SetInt("stops", stops);
    result.SetInt("reads", reads);
    result.SetInt("parses", parses);
    result.SetInt("running", running);
    result.SetInt("overlaps", overlaps);
    result.SetInt("strings", strings);
    {
        std::lock_guard<std::mutex> lock(g_opMutex);
        result.SetBool("busy", g_kernelBusy);
    }
    return result.Value();
}
NAPI_MODULE_INIT() {
    napi_value control;
    napi_create_function(env, "control", NAPI_AUTO_LENGTH, Control, nullptr, &control);
    napi_set_named_property(env, exports, "control", control);
    return Init(env, exports);
}
`;

function buildAndRun() {
  const windows = process.platform === 'win32';
  const cxx = process.env.CXX || (windows ? 'clang++' : 'c++');
  const cache = windows ? path.join(process.env.LOCALAPPDATA, 'node-gyp/Cache', process.versions.node)
    : path.resolve(path.dirname(process.execPath), '..');
  const include = process.env.NODE_INCLUDE_DIR || path.join(cache, 'include/node');
  if (!process.env.CXX && (!fs.existsSync(path.join(include, 'node_api.h')) ||
      spawnSync(cxx, ['--version']).error)) {
    console.log('SKIP host addon requires Node headers and a C++17 compiler (set CXX)');
    return;
  }
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'arkweb-cycle22-'));
  try {
    const addon = path.join(dir, 'bridge.node');
    fs.mkdirSync(path.join(dir, 'hilog'));
    fs.mkdirSync(path.join(dir, 'napi'));
    fs.writeFileSync(path.join(dir, 'napi/native_api.h'), '#include <node_api.h>\n');
    fs.writeFileSync(path.join(dir, 'hilog/log.h'),
      '#define OH_LOG_INFO(...)\n#define OH_LOG_ERROR(...)\n#define OH_LOG_WARN(...)\n');
    const args = ['-std=c++17', '-shared', '-I', dir, '-I', root, '-I', include, '-o', addon];
    if (windows) {
      fs.writeFileSync(path.join(dir, 'dlfcn.h'), `
        #define dlopen(...) nullptr
        #define dlerror() nullptr
        #define dlsym(...) ((void *)0)
        #define dlclose(...) ((void)0)
        #define setenv(...) ((void)0)
      `);
      args.push('-static', process.env.NODE_LIB || path.join(cache, process.arch, 'node.lib'));
    } else {
      args.push('-fPIC', '-pthread');
      if (process.platform === 'darwin') args.push('-undefined', 'dynamic_lookup');
    }
    const build = spawnSync(cxx, [...args, '-x', 'c++', '-'], { input: fixture, encoding: 'utf8', timeout: 60000 });
    assert.equal(build.status, 0, build.error?.message || build.stderr);
    // A deadlocked JS thread cannot fire its own watchdog.
    const run = spawnSync(process.execPath, [__filename, addon], { timeout: 20000, encoding: 'utf8',
      env: { ...process.env, UV_THREADPOOL_SIZE: '4' } });
    assert.equal(run.status, 0, run.error?.message || run.stderr || run.stdout);
    process.stdout.write(run.stdout);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

async function exercise(api) {
  const inspect = api.control;
  async function until(predicate) {
    const deadline = Date.now() + 3000;
    while (!predicate(inspect())) {
      assert.ok(Date.now() < deadline, 'worker failed to reach expected state');
      await delay(2);
    }
  }
  assert.deepEqual(await api.coreStatusAsync(), api.coreStatus());
  assert.deepEqual(await api.coreStopAsync(), api.coreStop());
  assert.equal(await api.normalizeSubscriptionAsync('x'), api.normalizeSubscription('x'));
  inspect(9);
  inspect(8);
  assert.match((await api.coreStart('queue-failure')).error, /schedule/);
  inspect(1);
  const first = api.coreStart('blocked-init');
  await until(s => s.inits === 1);
  assert.match((await api.coreStart('duplicate')).error, /is starting/);
  assert.equal(api.coreStatus().ok, false);
  assert.equal((await api.coreStatusAsync()).ok, false);
  assert.equal(inspect().reads, 0);
  assert.equal(api.coreCancelStart().ok, true);
  assert.equal(api.coreCancelStart().ok, true);
  assert.equal(api.coreStop().ok, true);
  assert.equal((await api.coreStopAsync()).ok, true);
  assert.match((await first).lastError, /cancelled/);
  assert.match((await api.coreStart('bounded-retry')).lastError, /retry later/);
  assert.equal(inspect().stops, 0);
  const replacement = api.coreStart('replacement');
  inspect(2); // release the stale init, hold the replacement inside fnStart
  await until(s => s.starts === 1);
  assert.equal(inspect().stops, 1);
  assert.equal(inspect().inits, 2);
  assert.match((await api.coreStart('still-pending')).error, /is starting/);
  assert.equal((await api.coreStopAsync()).ok, true);
  assert.match((await replacement).lastError, /cancelled/);
  inspect(0);
  await until(s => !s.busy && s.stops === 2);
  assert.equal(api.coreStatus().running, 0);

  // The existing ArkTS timeout path uses the synchronous stop directly.
  inspect(1);
  const timedOut = api.coreStart('legacy-timeout');
  await until(s => s.inits === 3);
  assert.equal(api.coreStop().ok, true);
  assert.match((await timedOut).lastError, /cancelled/);
  assert.equal(api.coreStatus().ok, false);
  inspect(0);
  await until(s => !s.busy && s.stops === 3);
  assert.equal(inspect().starts, 1);

  // Hold the event loop between worker exit and CompleteStart.
  const late = api.coreStart('late-completion');
  const deadline = Date.now() + 3000;
  const sleep = new Int32Array(new SharedArrayBuffer(4));
  while (!inspect().running || inspect().busy) {
    assert.ok(Date.now() < deadline);
    Atomics.wait(sleep, 0, 0, 1);
  }
  assert.equal(api.coreStatus().ok, false);
  inspect(8); // mandatory cleanup survives one scheduling failure
  assert.equal(api.coreStop().ok, true);
  const next = api.coreStart('after-late-cancel');
  assert.equal((await late).ok, false);
  assert.equal((await next).ok, true);
  assert.equal(inspect().stops, 4);
  assert.equal(api.coreCancelStart().ok, true);
  assert.equal(api.coreStatus().running, 1);
  assert.deepEqual(await api.coreStatusAsync(), api.coreStatus());
  inspect(8);
  assert.equal((await api.coreStopAsync()).ok, false);
  assert.equal(api.coreStatus().running, 1, 'unqueued ordinary stop cannot latch a busy status');
  console.log('PASS hung init, bounded retry, stale start, late completion and exactly-once cleanup');

  const before = inspect(4);
  const reading = api.coreStatusAsync();
  await until(s => s.reads > before.reads);
  const stopping = api.coreStopAsync();
  assert.equal(api.coreStatus().ok, false);
  assert.equal(inspect().stops, before.stops);
  inspect(3);
  await until(s => s.stops > before.stops);
  assert.equal((await reading).ok, false);
  assert.equal((await api.coreStatusAsync()).ok, false);
  inspect(0);
  assert.equal((await stopping).ok, true);
  assert.equal(api.coreStatus().running, 0);
  assert.equal(inspect().overlaps, 0);
  const input = '{"providers":["local"]}';
  inspect(5);
  const parsed = api.normalizeSubscriptionAsync(input);
  await until(s => s.parses === 1);
  inspect(0);
  assert.equal(await parsed, api.normalizeSubscription(input));
  assert.equal(await api.normalizeSubscriptionAsync(''), api.normalizeSubscription(''));
  inspect(8);
  assert.equal((await api.coreStatusAsync()).ok, false);
  inspect(8);
  assert.equal(JSON.parse(await api.normalizeSubscriptionAsync(input)).ok, false);
  assert.equal(inspect().strings, 0);
  console.log('PASS non-blocking stop, status and normalization, queue failures and string ownership');

  // Occupy all four workers so the cancellation must happen before ExecuteStart.
  const prior = inspect(5);
  const occupied = Array.from({ length: 4 }, () => api.normalizeSubscriptionAsync(input));
  await until(s => s.parses === prior.parses + 4);
  const queued = api.coreStart('queued');
  assert.equal(api.coreCancelStart().ok, true);
  assert.match((await queued).lastError, /cancelled/);
  const retry = api.coreStart('after-queued-cancel');
  inspect(0);
  await Promise.all(occupied);
  assert.equal((await retry).ok, true);
  assert.equal(inspect().inits, prior.inits + 1);
  assert.equal(inspect().stops, prior.stops + 1);
  assert.equal(api.coreStatus().running, 1);
  assert.equal(api.coreStop().ok, true);
  assert.equal(inspect().overlaps, 0);
  assert.equal(inspect().strings, 0);
  console.log('PASS queued cancellation with a saturated worker pool and immediate replacement');
}

if (process.argv[2]?.endsWith('.node')) {
  const api = require(process.argv[2]);
  exercise(api).catch(error => { console.error(error); process.exitCode = 1; })
    .finally(() => api.control(0));
} else {
  checkContract();
  buildAndRun();
}
