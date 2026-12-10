/*
 * Mihomo kernel NAPI bridge layer.
 *
 * ===========================================================================
 * Kernel provenance & design notes
 * ===========================================================================
 *
 * The kernel libmihomo_core.so is our own cross-compiled stock mihomo
 * (not a third-party TUN/VPN build). Goal: proxy only this application -
 * local SOCKS5/HTTP mixed inbound + ArkWeb applyProxyOverride - so no VPN
 * permission, no TUN, no global traffic takeover.
 *
 * Build (see tools/mihomo/build-ohos.ps1):
 *   Huawei ohos Go toolchain go1.24.5.ohosv1r1 (official Go does not support openharmony)
 *   GOOS=openharmony GOARCH=arm64 CGO_ENABLED=1
 *   Entry point tools/mihomo/cshared_main.go exports the Mihomo* functions.
 *
 * Key check: the produced TLS relocation must be R_AARCH64_TLSDESC
 * (older toolchains emit IE-TLS which the OHOS musl loader rejects on dlopen).
 *
 * ===========================================================================
 * Runtime loading conventions
 * ===========================================================================
 * 1) dlopen with the BARE library name (never an absolute path): OHOS
 *    dynamic-linker namespace isolation rejects bundle-internal .so paths
 *    with "check ns accessible failed".
 * 2) All symbols are dlsym-bound at runtime; the kernel is NOT linked at
 *    compile time - the app starts even if the kernel is missing.
 * 3) Every export returns structured results with readable error strings,
 *    so failures never vanish silently.
 *
 * ===========================================================================
 * Threading model (iter38b)
 * ===========================================================================
 * `loadCore` is the legacy SYNCHRONOUS entry point: it performs
 * setenv/dlopen/dlsym/MihomoVersion on the calling (ArkUI main JS) thread.
 * `loadCoreAsync` runs the exact same work on a libuv worker thread and
 * resolves a Promise on the JS thread, so a 68 MB dlopen never blocks the
 * first frame while EntryAbility/Index are mounting.
 *
 * Shared state is serialized with three mutexes:
 *   - g_loadMutex: one load path at a time (sync + async); setenv/dlopen/
 *     dlsym/version all execute under it;
 *   - g_coreMutex: guards the CoreHandle (library handle, bound symbols,
 *     libPath, loadError); every reader copies a snapshot under it and then
 *     releases the lock before calling into the kernel;
 *   - g_opMutex: serializes kernel lifecycle operations (MihomoInit /
 *     MihomoStart / MihomoStop) so a stop can never interleave with a start.
 * The handle is never cleared after a successful load, so a snapshot taken
 * while it is non-null stays valid for the process lifetime.
 */

#include <string>
#include <dlfcn.h>
#include <atomic>
#include <chrono>
#include <memory>
#include <mutex>
#include "web_egress_gate.h"

#include "napi/native_api.h"
#include <hilog/log.h>

#undef LOG_DOMAIN
#undef LOG_TAG
#define LOG_DOMAIN 0x3200
#define LOG_TAG "ArkWebChatGptMihomo"

// Kernel C ABI (mirrors cshared_main.go exports)
using FnInit = int (*)(const char *configPath);
using FnNoArgInt = int (*)();
using FnStr = char *(*)();
using FnFree = void (*)(char *);
using FnNormalize = char *(*)(const char *);

namespace {

struct CoreHandle {
    void *handle = nullptr;
    FnInit fnInit = nullptr;
    FnNoArgInt fnStart = nullptr;
    FnNoArgInt fnStop = nullptr;
    FnNoArgInt fnIsRunning = nullptr;
    FnStr fnVersion = nullptr;
    FnStr fnLastError = nullptr;
    FnFree fnFree = nullptr;
    FnNormalize fnNormalize = nullptr;
    std::string loadError;
    std::string libPath;
};

CoreHandle g_core;
/** Serializes load paths (sync + async): setenv/dlopen/dlsym/version. */
std::mutex g_loadMutex;
/** Guards g_core: handle, bound symbols, libPath, loadError. */
std::mutex g_coreMutex;
/** Serializes kernel lifecycle ops (MihomoInit/MihomoStart/MihomoStop). */
std::mutex g_opMutex;
std::atomic<bool> g_startPending{false};
std::atomic<bool> g_stopRequested{false};

/** Consistent copy of the bound kernel symbols (taken under g_coreMutex). */
struct CoreSnapshot {
    void *handle = nullptr;
    FnInit fnInit = nullptr;
    FnNoArgInt fnStart = nullptr;
    FnNoArgInt fnStop = nullptr;
    FnNoArgInt fnIsRunning = nullptr;
    FnStr fnVersion = nullptr;
    FnStr fnLastError = nullptr;
    FnFree fnFree = nullptr;
    FnNormalize fnNormalize = nullptr;
    std::string libPath;
};

CoreSnapshot SnapshotCore() {
    std::lock_guard<std::mutex> lock(g_coreMutex);
    CoreSnapshot snapshot;
    snapshot.handle = g_core.handle;
    snapshot.fnInit = g_core.fnInit;
    snapshot.fnStart = g_core.fnStart;
    snapshot.fnStop = g_core.fnStop;
    snapshot.fnIsRunning = g_core.fnIsRunning;
    snapshot.fnVersion = g_core.fnVersion;
    snapshot.fnLastError = g_core.fnLastError;
    snapshot.fnFree = g_core.fnFree;
    snapshot.fnNormalize = g_core.fnNormalize;
    snapshot.libPath = g_core.libPath;
    return snapshot;
}

bool GetStringArg(napi_env env, napi_value value, std::string &out) {
    size_t len = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok || len == 0) {
        return false;
    }
    out.resize(len + 1);
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, &out[0], len + 1, &copied) != napi_ok) {
        return false;
    }
    out.resize(copied);
    return true;
}

napi_value MakeString(napi_env env, const std::string &s) {
    napi_value v = nullptr;
    napi_create_string_utf8(env, s.c_str(), s.size(), &v);
    return v;
}

struct ResultBuilder {
    napi_env env;
    napi_value obj;
    explicit ResultBuilder(napi_env e) : env(e) {
        napi_create_object(env, &obj);
    }
    void SetBool(const char *k, bool v) {
        napi_value n = nullptr;
        napi_get_boolean(env, v, &n);
        napi_set_named_property(env, obj, k, n);
    }
    void SetInt(const char *k, int32_t v) {
        napi_value n = nullptr;
        napi_create_int32(env, v, &n);
        napi_set_named_property(env, obj, k, n);
    }
    void SetStr(const char *k, const std::string &v) {
        napi_set_named_property(env, obj, k, MakeString(env, v));
    }
    napi_value Value() const { return obj; }
};

/**
 * Read a kernel-returned string and free it immediately.
 * The kernel returns a freshly allocated CString on every call
 * (see cshared_main.go C.CString); skipping the free leaks memory,
 * so this helper always takes ownership.
 */
std::string TakeString(FnStr fn, FnFree freeFn) {
    if (fn == nullptr) {
        return std::string();
    }
    char *p = fn();
    if (p == nullptr) {
        return std::string();
    }
    std::string s(p);
    if (freeFn != nullptr) {
        freeFn(p);
    }
    return s;
}

/** Plain-data outcome of one load attempt (safe to hand to a worker thread). */
struct LoadOutcome {
    bool ok = false;
    bool alreadyLoaded = false;
    std::string path;
    std::string version;
    std::string error;
    int symbols = 0;
};

/**
 * Load the kernel. Runs on the caller's thread; `loadCoreAsync` invokes the
 * exact same function from a libuv worker thread, so NOTHING here may touch
 * a napi_env / napi_value.
 *
 * ===========================================================================
 * SAFE_PATHS must be set BEFORE dlopen (hard-won lesson)
 * ===========================================================================
 * In mihomo's constant/path.go, safePaths is read once during package init:
 *
 *     var defaultPath = initDefaultPath()
 *     func initDefaultPath() *path {
 *         for _, safePath := range filepath.SplitList(os.Getenv("SAFE_PATHS")) { ... }
 *     }
 *
 * Go package-level variable initialization and init() all run at dlopen
 * time. Calling setenv later (e.g. inside MihomoInit) is too late - the
 * kernel has already read an empty value and validation fails with
 * "path is not subpath of home directory or SAFE_PATHS".
 *
 * Conclusion: setenv MUST happen before dlopen. That is why this function
 * resolves the app directory first and loads afterwards.
 */
void PerformLoad(const std::string &bundleCodeDir, const std::string &safeDir,
                 LoadOutcome &out) {
    (void)bundleCodeDir;
    // One loader at a time: two concurrent loads would both dlopen and race
    // on the single CoreHandle.
    std::lock_guard<std::mutex> loadLock(g_loadMutex);
    FnStr existingVersion = nullptr;
    FnFree existingFree = nullptr;
    {
        std::lock_guard<std::mutex> coreLock(g_coreMutex);
        if (g_core.handle != nullptr) {
            out.ok = true;
            out.alreadyLoaded = true;
            out.path = g_core.libPath;
            existingVersion = g_core.fnVersion;
            existingFree = g_core.fnFree;
        }
    }
    if (out.alreadyLoaded) {
        // Repeated calls return the first result without re-dlopening.
        out.version = TakeString(existingVersion, existingFree);
        return;
    }

    // [KEY] setenv before dlopen.
    // safeDir is the app private directory (filesDir); the kernel writes
    // rule-set caches under it.
    if (!safeDir.empty()) {
        setenv("SAFE_PATHS", safeDir.c_str(), 1);
        // HOME too: mihomo's homeDir logic prefers HOME, and some path
        // validation falls back to the home directory, so setting both
        // removes edge cases.
        setenv("HOME", safeDir.c_str(), 1);
        OH_LOG_INFO(LOG_APP, "pre-dlopen SAFE_PATHS=%{public}s", safeDir.c_str());
    } else {
        OH_LOG_WARN(LOG_APP, "LoadCore missing safeDir, rule-set path validation may fail");
    }

    // Bare library name load: see header "runtime loading conventions" item 1.
    const char *libName = "libmihomo_core.so";
    const auto began = std::chrono::steady_clock::now();

    void *h = dlopen(libName, RTLD_NOW | RTLD_LOCAL);
    if (h == nullptr) {
        const char *e = dlerror();
        out.path = libName;
        out.error = e ? std::string(e) : std::string("dlopen returned nullptr");
        {
            std::lock_guard<std::mutex> coreLock(g_coreMutex);
            g_core.loadError = out.error;
        }
        OH_LOG_ERROR(LOG_APP, "dlopen(%{public}s) failed: %{public}s", libName,
                     out.error.c_str());
        return;
    }

    // Bind every symbol into LOCALS first: the global handle is published in
    // one step below, so a concurrent reader can never observe a half-bound
    // CoreHandle.
    FnInit fnInit = reinterpret_cast<FnInit>(dlsym(h, "MihomoInit"));
    FnNoArgInt fnStart = reinterpret_cast<FnNoArgInt>(dlsym(h, "MihomoStart"));
    FnNoArgInt fnStop = reinterpret_cast<FnNoArgInt>(dlsym(h, "MihomoStop"));
    FnNoArgInt fnIsRunning = reinterpret_cast<FnNoArgInt>(dlsym(h, "MihomoIsRunning"));
    FnStr fnVersion = reinterpret_cast<FnStr>(dlsym(h, "MihomoVersion"));
    FnStr fnLastError = reinterpret_cast<FnStr>(dlsym(h, "MihomoLastError"));
    FnFree fnFree = reinterpret_cast<FnFree>(dlsym(h, "MihomoFree"));
    FnNormalize fnNormalize = reinterpret_cast<FnNormalize>(dlsym(h, "MihomoNormalizeSubscription"));

    bool hasCore = (fnInit != nullptr) && (fnStart != nullptr) && (fnStop != nullptr);
    int symbols = (fnInit ? 1 : 0) + (fnStart ? 1 : 0) + (fnStop ? 1 : 0) +
                  (fnIsRunning ? 1 : 0) + (fnVersion ? 1 : 0) +
                  (fnLastError ? 1 : 0) + (fnFree ? 1 : 0);

    std::string version = TakeString(fnVersion, fnFree);
    if (!hasCore) {
        // [KEY] Roll the failed load back completely. Leaving the handle set
        // made every RETRY return {ok:true, note:"already_loaded"} even
        // though the kernel symbols were never bound.
        dlclose(h);
        out.path = libName;
        out.version = version;
        out.symbols = symbols;
        out.error = "dlopen ok but missing key symbols MihomoInit/MihomoStart/MihomoStop";
        {
            std::lock_guard<std::mutex> coreLock(g_coreMutex);
            g_core.loadError = out.error;
        }
        OH_LOG_ERROR(LOG_APP, "dlopen ok but kernel symbols missing path=%{public}s",
                     libName);
        return;
    }

    {
        std::lock_guard<std::mutex> coreLock(g_coreMutex);
        g_core.handle = h;
        g_core.fnInit = fnInit;
        g_core.fnStart = fnStart;
        g_core.fnStop = fnStop;
        g_core.fnIsRunning = fnIsRunning;
        g_core.fnVersion = fnVersion;
        g_core.fnLastError = fnLastError;
        g_core.fnFree = fnFree;
        g_core.fnNormalize = fnNormalize;
        g_core.libPath = libName;
        g_core.loadError.clear();
    }

    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - began).count();
    OH_LOG_INFO(LOG_APP,
                "dlopen ok path=%{public}s version=%{public}s hasCore=%{public}d "
                "symbols=%{public}d durationMs=%{public}lld",
                libName, version.c_str(), static_cast<int>(hasCore), symbols,
                static_cast<long long>(elapsed));

    out.ok = true;
    out.path = libName;
    out.version = version;
    out.symbols = symbols;
}

/** Serialize one LoadOutcome into the structured NAPI result object. */
napi_value BuildLoadResult(napi_env env, const LoadOutcome &out) {
    ResultBuilder r(env);
    r.SetBool("ok", out.ok);
    r.SetStr("path", out.path);
    r.SetStr("version", out.version);
    if (out.alreadyLoaded) {
        r.SetStr("note", std::string("already_loaded"));
    } else {
        r.SetInt("symbols", out.symbols);
    }
    if (!out.ok) {
        r.SetStr("error", out.error);
    }
    return r.Value();
}

/** JS THREAD: synchronous load (legacy entry point, kept for tests). */
napi_value LoadCore(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    ResultBuilder r(env);
    std::string dir;
    if (!GetStringArg(env, args[0], dir)) {
        r.SetBool("ok", false);
        r.SetStr("error", std::string("missing bundleCodeDir argument"));
        return r.Value();
    }
    // args[1] is the app private directory (filesDir); absent is tolerated
    // for parity with the historical signature, but logged as a warning by
    // PerformLoad.
    std::string safeDir;
    if (argc >= 2) {
        GetStringArg(env, args[1], safeDir);
    }

    LoadOutcome out;
    PerformLoad(dir, safeDir, out);
    return BuildLoadResult(env, out);
}

struct LoadWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    std::string bundleCodeDir;
    std::string safeDir;
    LoadOutcome outcome;
};

// Runs on a libuv worker thread. No NAPI values may be accessed here.
void ExecuteLoad(napi_env, void *data) {
    auto *load = static_cast<LoadWork *>(data);
    const auto began = std::chrono::steady_clock::now();
    PerformLoad(load->bundleCodeDir, load->safeDir, load->outcome);
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - began).count();
    OH_LOG_INFO(LOG_APP,
                "loadCoreAsync worker ok=%{public}d already=%{public}d durationMs=%{public}lld",
                static_cast<int>(load->outcome.ok),
                static_cast<int>(load->outcome.alreadyLoaded),
                static_cast<long long>(elapsed));
}

// Runs on the JS thread once the worker finished (success OR error path).
void CompleteLoad(napi_env env, napi_status status, void *data) {
    std::unique_ptr<LoadWork> load(static_cast<LoadWork *>(data));
    if (status != napi_ok) {
        load->outcome.ok = false;
        load->outcome.alreadyLoaded = false;
        load->outcome.error = "core load task did not complete";
    }
    napi_value result = BuildLoadResult(env, load->outcome);
    if (load->deferred != nullptr) {
        napi_resolve_deferred(env, load->deferred, result);
    }
    // Zero leaks on BOTH paths: every queued async work is deleted here.
    if (load->work != nullptr) {
        napi_delete_async_work(env, load->work);
        load->work = nullptr;
    }
}

/**
 * JS-THREAD ENTRY: asynchronous single-flight-friendly load.
 *
 * setenv/dlopen/dlsym/MihomoVersion all execute inside ExecuteLoad on a
 * libuv worker thread, so the ArkUI main JS thread is never blocked by the
 * 68 MB kernel load. An already-loaded kernel resolves immediately on the
 * JS thread without touching dlopen again.
 */
napi_value LoadCoreAsync(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);

    auto load = std::make_unique<LoadWork>();
    napi_value promise = nullptr;
    if (napi_create_promise(env, &load->deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "failed to create core load promise");
        return nullptr;
    }

    std::string dir;
    if (argc == 0 || !GetStringArg(env, args[0], dir)) {
        ResultBuilder result(env);
        result.SetBool("ok", false);
        result.SetStr("error", std::string("missing bundleCodeDir argument"));
        napi_resolve_deferred(env, load->deferred, result.Value());
        return promise;
    }
    std::string safeDir;
    if (argc >= 2) {
        GetStringArg(env, args[1], safeDir);
    }

    // Fast path: already loaded -> resolve immediately, never re-dlopen.
    bool alreadyLoaded = false;
    {
        std::lock_guard<std::mutex> coreLock(g_coreMutex);
        alreadyLoaded = g_core.handle != nullptr;
    }
    if (alreadyLoaded) {
        LoadOutcome loaded;
        PerformLoad(dir, safeDir, loaded);
        napi_resolve_deferred(env, load->deferred, BuildLoadResult(env, loaded));
        return promise;
    }

    load->bundleCodeDir = dir;
    load->safeDir = safeDir;
    napi_value resource = MakeString(env, "MihomoCoreLoad");
    napi_status queued = napi_create_async_work(env, nullptr, resource,
        ExecuteLoad, CompleteLoad, load.get(), &load->work);
    if (queued == napi_ok) {
        queued = napi_queue_async_work(env, load->work);
    }
    if (queued == napi_ok) {
        load.release();
        return promise;
    }
    if (load->work != nullptr) {
        napi_delete_async_work(env, load->work);
        load->work = nullptr;
    }
    ResultBuilder result(env);
    result.SetBool("ok", false);
    result.SetStr("error", std::string("failed to schedule core load task"));
    napi_resolve_deferred(env, load->deferred, result.Value());
    return promise;
}

struct StartWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
    /** Bound symbols captured on the JS thread when the work was queued. */
    CoreSnapshot core;
    std::string configPath;
    std::string error;
    int ret = -1;
    bool stopped = false;
};

// This callback runs on a worker thread. No NAPI values may be accessed here.
void ExecuteStart(napi_env, void *data) {
    auto *startup = static_cast<StartWork *>(data);
    const auto began = std::chrono::steady_clock::now();
    // Serialize the whole init/start/stop sequence against a concurrent
    // stop or a kernel load publishing fresh symbols.
    std::lock_guard<std::mutex> opLock(g_opMutex);
    if (!g_stopRequested.load()) {
        startup->ret = startup->core.fnInit(startup->configPath.c_str());
        if (startup->ret == 0 && !g_stopRequested.load()) {
            startup->ret = startup->core.fnStart();
        }
        startup->error = TakeString(startup->core.fnLastError, startup->core.fnFree);
    }
    if (g_stopRequested.load()) {
        if (startup->core.fnStop != nullptr) {
            startup->core.fnStop();
        }
        startup->ret = -1;
        startup->error = "proxy startup cancelled";
        startup->stopped = true;
    }
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - began).count();
    OH_LOG_INFO(LOG_APP, "Mihomo startup worker ret=%{public}d durationMs=%{public}lld",
                startup->ret, static_cast<long long>(elapsed));
}

void CompleteStart(napi_env env, napi_status status, void *data) {
    std::unique_ptr<StartWork> startup(static_cast<StartWork *>(data));
    // A stop can arrive after ExecuteStart finishes but before this callback runs.
    if (status != napi_ok) {
        startup->ret = -1;
        startup->error = "proxy startup task did not complete";
    } else if (g_stopRequested.load() && !startup->stopped) {
        napi_delete_async_work(env, startup->work);
        startup->work = nullptr;
        napi_value resource = MakeString(env, "MihomoStartupCancel");
        napi_status queued = napi_create_async_work(env, nullptr, resource,
            ExecuteStart, CompleteStart, startup.get(), &startup->work);
        if (queued == napi_ok) { queued = napi_queue_async_work(env, startup->work); }
        if (queued == napi_ok) {
            startup.release();
            return;
        }
        startup->ret = -1;
        startup->error = "failed to schedule proxy startup cancellation task";
    }
    g_startPending.store(false);
    ResultBuilder result(env);
    result.SetBool("ok", startup->ret == 0);
    result.SetInt("ret", startup->ret);
    result.SetStr("lastError", startup->error);
    napi_resolve_deferred(env, startup->deferred, result.Value());
    if (startup->work != nullptr) { napi_delete_async_work(env, startup->work); }
}

/** Parse and start on the worker pool; resolve the result on the JS thread. */
napi_value CoreStart(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    auto startup = std::make_unique<StartWork>();
    napi_value promise = nullptr;
    if (napi_create_promise(env, &startup->deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "failed to create proxy startup promise");
        return nullptr;
    }
    const CoreSnapshot core = SnapshotCore();
    startup->core = core;
    std::string error;
    if (core.handle == nullptr || core.fnInit == nullptr || core.fnStart == nullptr) {
        error = "kernel not loaded";
    } else if (argc == 0 || !GetStringArg(env, args[0], startup->configPath)) {
        error = "missing config file path";
    } else if (g_startPending.exchange(true)) {
        error = "proxy kernel is starting";
    } else {
        g_stopRequested.store(false);
        napi_value resource = MakeString(env, "MihomoStartup");
        napi_status queued = napi_create_async_work(env, nullptr, resource,
            ExecuteStart, CompleteStart, startup.get(), &startup->work);
        if (queued == napi_ok) {
            queued = napi_queue_async_work(env, startup->work);
        }
        if (queued == napi_ok) {
            startup.release();
            return promise;
        }
        if (startup->work != nullptr) { napi_delete_async_work(env, startup->work); }
        g_startPending.store(false);
        error = "failed to schedule proxy startup task";
    }
    ResultBuilder result(env);
    result.SetBool("ok", false);
    result.SetStr("error", error);
    napi_resolve_deferred(env, startup->deferred, result.Value());
    return promise;
}

/** Stop the kernel. */
napi_value CoreStop(napi_env env, napi_callback_info info) {
    (void)info;
    ResultBuilder r(env);
    if (g_startPending.load()) {
        g_stopRequested.store(true);
        r.SetBool("ok", true);
        return r.Value();
    }
    const CoreSnapshot core = SnapshotCore();
    if (core.handle == nullptr || core.fnStop == nullptr) {
        r.SetBool("ok", false);
        r.SetStr("error", std::string("kernel not loaded"));
        return r.Value();
    }
    std::lock_guard<std::mutex> opLock(g_opMutex);
    // A start may have been queued while this call waited for the op lock.
    if (g_startPending.load()) {
        g_stopRequested.store(true);
        r.SetBool("ok", true);
        return r.Value();
    }
    int ret = core.fnStop();
    OH_LOG_INFO(LOG_APP, "MihomoStop ret=%{public}d", ret);
    r.SetBool("ok", ret == 0);
    r.SetInt("ret", ret);
    return r.Value();
}

/** Query runtime status. */
napi_value CoreStatus(napi_env env, napi_callback_info info) {
    (void)info;
    ResultBuilder r(env);
    const CoreSnapshot core = SnapshotCore();
    if (core.handle == nullptr) {
        r.SetBool("ok", false);
        r.SetStr("error", std::string("kernel not loaded"));
        return r.Value();
    }
    int running = core.fnIsRunning ? core.fnIsRunning() : -1;
    r.SetBool("ok", true);
    r.SetInt("running", running);
    r.SetStr("version", TakeString(core.fnVersion, core.fnFree));
    r.SetStr("lastError", TakeString(core.fnLastError, core.fnFree));
    r.SetStr("path", core.libPath);
    return r.Value();
}

napi_value NormalizeSubscription(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const CoreSnapshot core = SnapshotCore();
    std::string input;
    if (core.fnNormalize == nullptr || argc == 0 || !GetStringArg(env, args[0], input)) {
        return MakeString(env, "{\"ok\":false,\"error\":\"subscription parser not ready\",\"providers\":[]}");
    }
    char *output = core.fnNormalize(input.c_str());
    std::string result = output ? output : "{\"ok\":false,\"error\":\"subscription parse failed\",\"providers\":[]}";
    if (output && core.fnFree) { core.fnFree(output); }
    return MakeString(env, result);
}

napi_value WebEgressPort(napi_env env, napi_callback_info info) {
    (void)info;
    napi_value result = nullptr;
    napi_create_int32(env, muse::EnsureWebEgressGate(), &result);
    return result;
}

napi_value WebEgressBlock(napi_env env, napi_callback_info info) {
    size_t argc = 1;
    napi_value arg = nullptr;
    bool handoff = false;
    napi_get_cb_info(env, info, &argc, &arg, nullptr, nullptr);
    if (argc == 1) {
        napi_get_value_bool(env, arg, &handoff);
    }
    muse::BlockWebEgressGate(handoff);
    napi_value result = nullptr;
    napi_get_undefined(env, &result);
    return result;
}

napi_value WebEgressRoute(napi_env env, napi_callback_info info) {
    size_t argc = 2;
    napi_value args[2] = {nullptr, nullptr};
    int32_t port = -1;
    int32_t networkId = 0;
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    const bool valid = argc == 2 && napi_get_value_int32(env, args[0], &port) == napi_ok &&
        napi_get_value_int32(env, args[1], &networkId) == napi_ok;
    const bool opened = muse::OpenWebEgressGate(valid ? port : -1, networkId);
    napi_value result = nullptr;
    napi_get_boolean(env, opened, &result);
    return result;
}

}  // namespace

EXTERN_C_START
static napi_value Init(napi_env env, napi_value exports) {
    napi_property_descriptor desc[] = {
        {"loadCore", nullptr, LoadCore, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"loadCoreAsync", nullptr, LoadCoreAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStart", nullptr, CoreStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStop", nullptr, CoreStop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStatus", nullptr, CoreStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"normalizeSubscription", nullptr, NormalizeSubscription, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"webEgressPort", nullptr, WebEgressPort, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"webEgressBlock", nullptr, WebEgressBlock, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"webEgressRoute", nullptr, WebEgressRoute, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    napi_define_properties(env, exports, sizeof(desc) / sizeof(desc[0]), desc);
    return exports;
}
EXTERN_C_END

static napi_module g_mihomoModule = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = nullptr,
    .nm_register_func = Init,
    .nm_modname = "mihomo",
    .nm_priv = nullptr,
    .reserved = {0},
};

extern "C" __attribute__((constructor)) void RegisterMihomoModule(void) {
    napi_module_register(&g_mihomoModule);
}
