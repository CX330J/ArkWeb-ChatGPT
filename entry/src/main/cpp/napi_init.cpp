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
 * Threading model
 * ===========================================================================
 * `loadCore` is the legacy SYNCHRONOUS entry point: it performs
 * setenv/dlopen/dlsym/MihomoVersion on the calling (ArkUI main JS) thread.
 * `loadCoreAsync` prepares/restores the process environment on the JS thread,
 * then runs the 68 MB dlopen/dlsym work on a libuv worker and resolves a
 * Promise on the JS thread.
 *
 * Shared state is serialized with three mutexes:
 *   - g_loadMutex: one dlopen/dlsym/version path at a time (sync + async);
 *   - g_environmentMutex: one JS-thread-owned setenv/unsetenv scope at a time;
 *   - g_coreMutex: guards the CoreHandle (library handle, bound symbols,
 *     libPath, loadError); every reader copies a snapshot under it and then
 *     releases the lock before calling into the kernel;
 *   - g_opMutex: protects start ownership, stop requests and status reads.
 *     The worker reserves the singleton with g_kernelBusy before dropping
 *     the lock for init/start/stop. Cancellation never waits for those calls.
 * The handle is never cleared after a successful load, so a snapshot taken
 * while it is non-null stays valid for the process lifetime.
 */

#include <string>
#include <dlfcn.h>
#include <chrono>
#include <condition_variable>
#include <cstdlib>
#include <cstdint>
#include <memory>
#include <mutex>
#include <utility>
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

constexpr size_t MAX_NAPI_STRING_BYTES = 32 * 1024 * 1024;
constexpr int STOP_OPERATION_WAIT_TIMEOUT_MS = 10000;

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
/** Keeps process-environment mutation on one JS-thread-owned load path. */
std::mutex g_environmentMutex;
/** Guards g_core: handle, bound symbols, libPath, loadError. */
std::mutex g_coreMutex;
struct StartWork;
// All lifecycle state below is protected by g_opMutex. A cancelled work item
// stays owned by its N-API completion callback, even after losing this slot.
std::mutex g_opMutex;
std::condition_variable g_kernelIdle;
uint64_t g_startGeneration = 0;
StartWork *g_startPending = nullptr;
bool g_kernelBusy = false;
bool g_stopRequested = false;
struct StopCompletion {
    bool finished = false;
    int ret = 0;
};
std::shared_ptr<StopCompletion> g_stopCompletion;
bool g_stopping = false;
unsigned g_statusReaders = 0;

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

enum class StringArgError { Invalid, TooLarge, EmbeddedNul };

const char *StringArgErrorText(StringArgError error, const char *invalid) {
    if (error == StringArgError::TooLarge) {
        return "input exceeds native limit (33554432 UTF-8 bytes)";
    }
    return error == StringArgError::EmbeddedNul ? "input contains embedded NUL bytes" : invalid;
}

bool GetStringArg(napi_env env, napi_value value, std::string &out, StringArgError *error = nullptr) {
    out.clear();
    if (error) {
        *error = StringArgError::Invalid;
    }
    size_t len = 0;
    if (napi_get_value_string_utf8(env, value, nullptr, 0, &len) != napi_ok || len == 0) {
        return false;
    }
    if (len > MAX_NAPI_STRING_BYTES) {
        if (error) {
            *error = StringArgError::TooLarge;
        }
        return false;
    }
    out.resize(len + 1);
    size_t copied = 0;
    if (napi_get_value_string_utf8(env, value, &out[0], len + 1, &copied) != napi_ok || copied != len) {
        out.clear();
        return false;
    }
    out.resize(copied);
    if (out.find('\0') != std::string::npos) {
        out.clear();
        if (error) {
            *error = StringArgError::EmbeddedNul;
        }
        return false;
    }
    return true;
}

struct SavedEnvironmentValue {
    bool existed = false;
    std::string value;
};

int WriteEnvironmentValue(const char *name, const char *value) {
#ifdef _WIN32
    return _putenv_s(name, value);
#else
    return setenv(name, value, 1);
#endif
}

int RemoveEnvironmentValue(const char *name) {
#ifdef _WIN32
    return _putenv_s(name, "");
#else
    return unsetenv(name);
#endif
}

class ScopedCoreEnvironment {
public:
    bool Prepare(const std::string &safeDir) {
        Capture("SAFE_PATHS", safePaths_);
        Capture("HOME", home_);
        active_ = true;
        return WriteEnvironmentValue("SAFE_PATHS", safeDir.c_str()) == 0 &&
            WriteEnvironmentValue("HOME", safeDir.c_str()) == 0;
    }

    bool Restore() {
        if (!active_) {
            return true;
        }
        const bool safePathsRestored = RestoreValue("SAFE_PATHS", safePaths_);
        const bool homeRestored = RestoreValue("HOME", home_);
        if (safePathsRestored && homeRestored) {
            active_ = false;
            return true;
        }
        return false;
    }

    ~ScopedCoreEnvironment() {
        Restore();
    }

private:
    static void Capture(const char *name, SavedEnvironmentValue &saved) {
        const char *current = std::getenv(name);
        saved.existed = current != nullptr;
        saved.value = current ? current : "";
    }

    static bool RestoreValue(const char *name, const SavedEnvironmentValue &saved) {
        return saved.existed ? WriteEnvironmentValue(name, saved.value.c_str()) == 0 :
            RemoveEnvironmentValue(name) == 0;
    }

    SavedEnvironmentValue safePaths_;
    SavedEnvironmentValue home_;
    bool active_ = false;
};

napi_value MakeString(napi_env env, const std::string &s) {
    napi_value v = nullptr;
    if (napi_create_string_utf8(env, s.c_str(), s.size(), &v) != napi_ok) {
        return nullptr;
    }
    return v;
}

struct ResultBuilder {
    napi_env env;
    napi_value obj = nullptr;
    bool valid = false;
    explicit ResultBuilder(napi_env e) : env(e) {
        valid = napi_create_object(env, &obj) == napi_ok;
    }
    void SetBool(const char *k, bool v) {
        if (!valid) {
            return;
        }
        napi_value n = nullptr;
        valid = napi_get_boolean(env, v, &n) == napi_ok &&
            napi_set_named_property(env, obj, k, n) == napi_ok;
    }
    void SetInt(const char *k, int32_t v) {
        if (!valid) {
            return;
        }
        napi_value n = nullptr;
        valid = napi_create_int32(env, v, &n) == napi_ok &&
            napi_set_named_property(env, obj, k, n) == napi_ok;
    }
    void SetStr(const char *k, const std::string &v) {
        if (!valid) {
            return;
        }
        napi_value value = MakeString(env, v);
        valid = value != nullptr && napi_set_named_property(env, obj, k, value) == napi_ok;
    }
    napi_value Value() const { return valid ? obj : nullptr; }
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
 * Load the kernel. Runs on the caller's thread for `loadCore`, or on a libuv
 * worker for `loadCoreAsync`; NOTHING here may touch a napi_env / napi_value.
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
                 LoadOutcome &out, ScopedCoreEnvironment *preparedEnvironment = nullptr) {
    (void)bundleCodeDir;
    std::unique_lock<std::mutex> environmentLock;
    if (preparedEnvironment == nullptr) {
        environmentLock = std::unique_lock<std::mutex>(g_environmentMutex, std::try_to_lock);
        if (!environmentLock.owns_lock()) {
            out.error = "core environment initialization is already in progress";
            return;
        }
    }
    // One loader at a time: two concurrent loads would both dlopen and race
    // on the single CoreHandle.
    std::unique_lock<std::mutex> loadLock(g_loadMutex);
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

    // The Go package reads these paths during dlopen, then their prior process
    // values are restored immediately so this app-private path is not global.
    ScopedCoreEnvironment localEnvironment;
    ScopedCoreEnvironment *scopedEnvironment = preparedEnvironment != nullptr ?
        preparedEnvironment : &localEnvironment;
    if (preparedEnvironment == nullptr && !safeDir.empty()) {
        if (!scopedEnvironment->Prepare(safeDir)) {
            const bool restored = scopedEnvironment->Restore();
            out.error = restored ? "failed to prepare kernel path environment" :
                "failed to restore process environment after preparation";
            std::lock_guard<std::mutex> coreLock(g_coreMutex);
            g_core.loadError = out.error;
            OH_LOG_ERROR(LOG_APP, "kernel path environment setup failed restored=%{public}d",
                static_cast<int>(restored));
            return;
        }
    } else if (preparedEnvironment == nullptr) {
        OH_LOG_WARN(LOG_APP, "LoadCore missing safeDir, rule-set path validation may fail");
    }

    // Bare library name load: see header "runtime loading conventions" item 1.
    const char *libName = "libmihomo_core.so";
    const auto began = std::chrono::steady_clock::now();

    void *h = dlopen(libName, RTLD_NOW | RTLD_LOCAL);
    const char *dlError = h == nullptr ? dlerror() : nullptr;
    const std::string loadError = dlError ? std::string(dlError) : std::string("dlopen returned nullptr");
    if (preparedEnvironment == nullptr && !scopedEnvironment->Restore()) {
        out.error = "failed to restore process environment after kernel load";
        {
            std::lock_guard<std::mutex> coreLock(g_coreMutex);
            g_core.loadError = out.error;
        }
        // A Go shared library may have started runtime goroutines in dlopen;
        // keep its handle resident if process environment restoration failed.
        OH_LOG_ERROR(LOG_APP, "kernel load environment restore failed loaded=%{public}d",
            static_cast<int>(h != nullptr));
        return;
    }
    if (h == nullptr) {
        out.path = libName;
        out.error = loadError;
        {
            std::lock_guard<std::mutex> coreLock(g_coreMutex);
            g_core.loadError = out.error;
        }
        OH_LOG_ERROR(LOG_APP, "dlopen(%{public}s) failed: %{public}s", libName, out.error.c_str());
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
    StringArgError argError = StringArgError::Invalid;
    if (argc == 0 || !GetStringArg(env, args[0], dir, &argError)) {
        r.SetBool("ok", false);
        r.SetStr("error", StringArgErrorText(argError, "missing bundleCodeDir argument"));
        return r.Value();
    }
    // args[1] is the app private directory (filesDir); absent is tolerated
    // for parity with the historical signature, but logged as a warning by
    // PerformLoad.
    std::string safeDir;
    if (argc >= 2 && !GetStringArg(env, args[1], safeDir, &argError) && argError != StringArgError::Invalid) {
        r.SetBool("ok", false);
        r.SetStr("error", StringArgErrorText(argError, "invalid safeDir argument"));
        return r.Value();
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
    std::unique_ptr<ScopedCoreEnvironment> environment;
    std::unique_lock<std::mutex> environmentLock;
};

// Runs on a libuv worker thread. No NAPI values may be accessed here.
void ExecuteLoad(napi_env, void *data) {
    auto *load = static_cast<LoadWork *>(data);
    const auto began = std::chrono::steady_clock::now();
    PerformLoad(load->bundleCodeDir, load->safeDir, load->outcome, load->environment.get());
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
    if (load->environment != nullptr) {
        if (!load->environment->Restore()) {
            load->outcome.ok = false;
            load->outcome.error = "failed to restore process environment after kernel load";
        }
        if (load->environmentLock.owns_lock()) {
            load->environmentLock.unlock();
        }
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
 * The environment scope is prepared and restored on the JS thread. The
 * expensive dlopen/dlsym/version work remains on the libuv worker thread, but
 * no worker thread calls setenv/unsetenv against the process environment.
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
    StringArgError argError = StringArgError::Invalid;
    if (argc == 0 || !GetStringArg(env, args[0], dir, &argError)) {
        ResultBuilder result(env);
        result.SetBool("ok", false);
        result.SetStr("error", StringArgErrorText(argError, "missing bundleCodeDir argument"));
        napi_resolve_deferred(env, load->deferred, result.Value());
        return promise;
    }
    std::string safeDir;
    if (argc >= 2 && !GetStringArg(env, args[1], safeDir, &argError) && argError != StringArgError::Invalid) {
        ResultBuilder result(env);
        result.SetBool("ok", false);
        result.SetStr("error", StringArgErrorText(argError, "invalid safeDir argument"));
        napi_resolve_deferred(env, load->deferred, result.Value());
        return promise;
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
    load->environmentLock = std::unique_lock<std::mutex>(g_environmentMutex, std::try_to_lock);
    if (!load->environmentLock.owns_lock()) {
        ResultBuilder result(env);
        result.SetBool("ok", false);
        result.SetStr("error", std::string("core environment initialization is already in progress"));
        napi_resolve_deferred(env, load->deferred, result.Value());
        return promise;
    }
    load->environment = std::make_unique<ScopedCoreEnvironment>();
    if (!safeDir.empty() && !load->environment->Prepare(safeDir)) {
        const bool restored = load->environment->Restore();
        load->environmentLock.unlock();
        ResultBuilder result(env);
        result.SetBool("ok", false);
        result.SetStr("error", restored ? "failed to prepare kernel path environment" :
            "failed to restore process environment after preparation");
        napi_resolve_deferred(env, load->deferred, result.Value());
        return promise;
    }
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
    if (load->environment != nullptr) {
        load->environment->Restore();
        if (load->environmentLock.owns_lock()) {
            load->environmentLock.unlock();
        }
    }
    ResultBuilder result(env);
    result.SetBool("ok", false);
    result.SetStr("error", std::string("failed to schedule core load task"));
    napi_resolve_deferred(env, load->deferred, result.Value());
    return promise;
}

struct AsyncWork {
    napi_async_work work = nullptr;
    napi_deferred deferred = nullptr;
};

template <typename T>
bool QueueWork(napi_env env, const char *name, std::unique_ptr<T> &task,
               napi_async_execute_callback execute, napi_async_complete_callback complete) {
    napi_value resource = MakeString(env, name);
    napi_status status = napi_create_async_work(env, nullptr, resource, execute, complete,
                                                task.get(), &task->work);
    if (status == napi_ok) {
        status = napi_queue_async_work(env, task->work);
    }
    if (status == napi_ok) {
        task.release(); // Only the completion callback owns a queued task.
        return true;
    }
    if (task->work != nullptr) {
        napi_delete_async_work(env, task->work);
        task->work = nullptr;
    }
    return false;
}

struct StartWork : AsyncWork {
    napi_env owner = nullptr;
    uint64_t generation = 0;
    /** Bound symbols captured on the JS thread when the work was queued. */
    CoreSnapshot core;
    std::string configPath;
    std::string error;
    int ret = -1;

    bool IsCurrentLocked() const {
        return g_startPending == this && generation == g_startGeneration;
    }

    bool IsCurrent() const {
        std::lock_guard<std::mutex> lock(g_opMutex);
        return IsCurrentLocked();
    }
};

// The caller owns the kernel until the stop returns. A concurrent stop joins
// this one, and a new start cannot touch the singleton until cleanup finishes.
int StopKernelLocked(std::unique_lock<std::mutex> &lock, const CoreSnapshot &core) {
    if (!g_stopCompletion || g_stopCompletion->finished) {
        g_stopCompletion = std::make_shared<StopCompletion>();
    }
    const auto completion = g_stopCompletion;
    g_kernelBusy = true;
    g_stopping = true;
    lock.unlock();
    const int ret = core.fnStop();
    OH_LOG_INFO(LOG_APP, "MihomoStop ret=%{public}d", ret);
    lock.lock();
    completion->ret = ret;
    completion->finished = true;
    g_stopRequested = ret != 0;
    g_stopping = false;
    g_kernelBusy = false;
    g_kernelIdle.notify_all();
    return ret;
}

// This callback runs on a worker thread. No NAPI values may be accessed here.
void ExecuteStart(napi_env, void *data) {
    auto *startup = static_cast<StartWork *>(data);
    const auto began = std::chrono::steady_clock::now();
    std::unique_lock<std::mutex> lock(g_opMutex);
    // A timed-out Go call cannot be killed or safely overlapped. Bound the
    // wait for its cleanup so retries cannot exhaust the worker pool.
    if (!g_kernelIdle.wait_for(lock, std::chrono::seconds(1), [startup] {
            return (!g_kernelBusy && !g_statusReaders) || !startup->IsCurrentLocked();
        })) {
        startup->error = "previous kernel operation has not finished; retry later";
        return;
    }
    if (!startup->IsCurrentLocked()) {
        return;
    }
    // A queued async stop may lose the race to this worker. Consume it here,
    // before init, so its late worker cannot stop the replacement kernel.
    if (g_stopRequested && StopKernelLocked(lock, startup->core) != 0) {
        startup->error = "failed to stop previous kernel";
        return;
    }
    if (!startup->IsCurrentLocked()) {
        return;
    }
    g_kernelBusy = true;
    lock.unlock();
    startup->ret = startup->core.fnInit(startup->configPath.c_str());
    if (startup->ret == 0 && startup->IsCurrent()) {
        startup->ret = startup->core.fnStart();
    }
    if (startup->IsCurrent()) {
        startup->error = TakeString(startup->core.fnLastError, startup->core.fnFree);
    }
    lock.lock();
    if (!startup->IsCurrentLocked()) {
        StopKernelLocked(lock, startup->core);
        startup->ret = -1;
    } else {
        g_kernelBusy = false;
        g_kernelIdle.notify_all();
    }
    lock.unlock();
    const auto elapsed = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - began).count();
    OH_LOG_INFO(LOG_APP, "Mihomo startup worker ret=%{public}d durationMs=%{public}lld",
                startup->ret, static_cast<long long>(elapsed));
}

void ResolveStart(napi_env env, napi_deferred deferred, int ret, const std::string &error) {
    ResultBuilder result(env);
    result.SetBool("ok", ret == 0);
    result.SetInt("ret", ret);
    result.SetStr("lastError", error);
    napi_resolve_deferred(env, deferred, result.Value());
}

void CompleteStart(napi_env env, napi_status status, void *data) {
    std::unique_ptr<StartWork> startup(static_cast<StartWork *>(data));
    bool current;
    {
        std::lock_guard<std::mutex> lock(g_opMutex);
        current = startup->IsCurrentLocked();
        if (current) {
            g_startPending = nullptr;
        }
    }
    // Same-env cancellation already settled the promise. A different JS
    // environment can invalidate a start but cannot resolve its deferred.
    if (startup->deferred != nullptr) {
        if (!current) {
            ResolveStart(env, startup->deferred, -1, "proxy startup cancelled");
        } else if (status != napi_ok) {
            ResolveStart(env, startup->deferred, -1, "proxy startup task did not complete");
        } else {
            ResolveStart(env, startup->deferred, startup->ret, startup->error);
        }
    }
    napi_delete_async_work(env, startup->work);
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
    startup->owner = env;
    startup->core = SnapshotCore();
    const CoreSnapshot &core = startup->core;
    std::string error;
    StringArgError argError = StringArgError::Invalid;
    if (!core.handle || !core.fnInit || !core.fnStart || !core.fnStop) {
        error = "kernel not loaded";
    } else if (argc == 0 || !GetStringArg(env, args[0], startup->configPath, &argError)) {
        error = StringArgErrorText(argError, "missing config file path");
    } else {
        std::lock_guard<std::mutex> lock(g_opMutex);
        if (g_startPending != nullptr) {
            error = "proxy kernel is starting";
        } else {
            startup->generation = ++g_startGeneration;
            g_startPending = startup.get();
        }
    }
    if (error.empty()) {
        if (QueueWork(env, "MihomoStartup", startup, ExecuteStart, CompleteStart)) {
            return promise;
        }
        std::lock_guard<std::mutex> lock(g_opMutex);
        if (startup->IsCurrentLocked()) {
            g_startPending = nullptr;
        }
        error = "failed to schedule proxy startup task";
    }
    ResultBuilder result(env);
    result.SetBool("ok", false);
    result.SetStr("error", error);
    napi_resolve_deferred(env, startup->deferred, result.Value());
    return promise;
}

struct StopWork : AsyncWork {
    CoreSnapshot core;
    std::shared_ptr<StopCompletion> completion;
    uint64_t rollbackGeneration = 0;
    bool cancelledStart = false;
    bool timedOut = false;
    int ret = 0;

    void SchedulingFailed() const {
        std::lock_guard<std::mutex> lock(g_opMutex);
        // Only undo our own unqueued ordinary stop. An abandoned start must
        // stay hidden until its cleanup succeeds or a retry drains it.
        if (rollbackGeneration && rollbackGeneration == g_startGeneration && !g_kernelBusy) {
            g_stopRequested = false;
            if (completion && !completion->finished) {
                completion->ret = -1;
                completion->finished = true;
            }
            g_kernelIdle.notify_all();
        }
    }
};

enum class StopAction { Acknowledged, Queue, Join };

// Invalidate on the calling JS thread, not when a possibly delayed stop
// worker runs. Settle the start now so the ArkTS startTail gate can advance.
StopAction RequestStop(napi_env env, StopWork &stop, bool cancelOnly) {
    napi_deferred deferred = nullptr;
    napi_async_work work = nullptr;
    StopAction action = StopAction::Acknowledged;
    {
        std::lock_guard<std::mutex> lock(g_opMutex);
        StartWork *pending = g_startPending;
        if (cancelOnly && !pending) {
            return action;
        }
        ++g_startGeneration;
        if (!pending && !g_stopRequested) {
            stop.rollbackGeneration = g_startGeneration;
        }
        g_stopRequested = true;
        if (pending) {
            stop.cancelledStart = true;
            g_startPending = nullptr;
            if (pending->owner == env) {
                deferred = std::exchange(pending->deferred, nullptr);
                work = pending->work;
            }
            g_kernelIdle.notify_all();
        }
        // A running init/start owns its cleanup, even if it never returns.
        if (!g_stopCompletion || g_stopCompletion->finished) {
            g_stopCompletion = std::make_shared<StopCompletion>();
        }
        stop.completion = g_stopCompletion;
        if (!g_kernelBusy || g_stopping) {
            // Even the legacy synchronous bindings only enqueue Go cleanup.
            // fnStop can wait for listeners and must never run on the JS thread.
            action = g_stopping ? StopAction::Join : StopAction::Queue;
        }
    }
    if (work) {
        // Only queued work is cancellable. CompleteStart always owns deletion.
        napi_cancel_async_work(env, work);
    }
    if (deferred) {
        ResolveStart(env, deferred, -1, "proxy startup cancelled");
    }
    return action;
}

int PerformStop(StopWork &stop) {
    std::unique_lock<std::mutex> lock(g_opMutex);
    // Join the captured request, including its failure result. A replacement
    // start may already have drained it; never stop that replacement kernel.
    if (!g_kernelIdle.wait_for(lock, std::chrono::milliseconds(STOP_OPERATION_WAIT_TIMEOUT_MS), [&stop] {
        return stop.completion->finished || (!g_kernelBusy && !g_statusReaders);
    })) {
        stop.timedOut = true;
        return -1;
    }
    if (stop.completion->finished) {
        return stop.completion->ret;
    }
    return StopKernelLocked(lock, stop.core);
}

napi_value BuildStopResult(napi_env env, int ret, const char *error = nullptr) {
    ResultBuilder result(env);
    result.SetBool("ok", ret == 0 && !error);
    if (error) {
        result.SetStr("error", error);
    } else {
        result.SetInt("ret", ret);
    }
    return result.Value();
}

void ExecuteStop(napi_env, void *data) {
    auto *stop = static_cast<StopWork *>(data);
    stop->ret = PerformStop(*stop);
}

void CompleteStop(napi_env env, napi_status status, void *data) {
    std::unique_ptr<StopWork> stop(static_cast<StopWork *>(data));
    if (status != napi_ok) {
        stop->SchedulingFailed();
    }
    if (stop->deferred) {
        const char *error = status != napi_ok ? "kernel stop task did not complete" :
            (stop->timedOut ? "kernel teardown join timed out" : nullptr);
        napi_resolve_deferred(env, stop->deferred, BuildStopResult(env, stop->ret,
            error));
    }
    napi_delete_async_work(env, stop->work);
}

napi_value StopOrCancel(napi_env env, bool cancelOnly, bool async) {
    auto stop = std::make_unique<StopWork>();
    napi_value promise = nullptr;
    if (async && napi_create_promise(env, &stop->deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "failed to create kernel stop promise");
        return nullptr;
    }
    stop->core = SnapshotCore();
    const char *error = nullptr;
    if (!stop->core.fnStop) {
        error = cancelOnly ? nullptr : "kernel not loaded";
    } else {
        const StopAction action = RequestStop(env, *stop, cancelOnly);
        if (action == StopAction::Queue || (async && action == StopAction::Join)) {
            // Covers cancellation between ExecuteStart and CompleteStart.
            // A replacement start can also drain this request before init.
            if (QueueWork(env, "MihomoStop", stop, ExecuteStop, CompleteStop) ||
                (stop->cancelledStart && QueueWork(env, "MihomoStartupCancel", stop, ExecuteStop, CompleteStop))) {
                return async ? promise : BuildStopResult(env, 0);
            }
            stop->SchedulingFailed();
            error = "failed to schedule kernel stop task";
        }
    }
    napi_value result = BuildStopResult(env, stop->ret, error);
    if (async) {
        napi_resolve_deferred(env, stop->deferred, result);
        return promise;
    }
    return result;
}

napi_value CoreCancelStart(napi_env env, napi_callback_info) {
    return StopOrCancel(env, true, false);
}

napi_value CoreStop(napi_env env, napi_callback_info) {
    return StopOrCancel(env, false, false);
}

napi_value CoreStopAsync(napi_env env, napi_callback_info) {
    return StopOrCancel(env, false, true);
}

struct StatusWork : AsyncWork {
    uint64_t generation = 0;
    int running = -1;
    std::string version;
    std::string lastError;
    std::string path;
    std::string error;
};

void ReadStatus(StatusWork &status) {
    const CoreSnapshot core = SnapshotCore();
    if (!core.handle) {
        status.error = "kernel not loaded";
        return;
    }
    // Never call Go getters against a partially applied or abandoned config.
    {
        std::lock_guard<std::mutex> lock(g_opMutex);
        if (g_kernelBusy || g_startPending || g_stopRequested) {
            status.error = "kernel lifecycle operation in progress";
            return;
        }
        ++g_statusReaders;
        status.generation = g_startGeneration;
    }
    status.running = core.fnIsRunning ? core.fnIsRunning() : -1;
    status.version = TakeString(core.fnVersion, core.fnFree);
    status.lastError = TakeString(core.fnLastError, core.fnFree);
    status.path = core.libPath;
    std::lock_guard<std::mutex> lock(g_opMutex);
    if (--g_statusReaders == 0) {
        g_kernelIdle.notify_all();
    }
}

napi_value BuildStatusResult(napi_env env, StatusWork &status) {
    if (status.error.empty()) {
        std::lock_guard<std::mutex> lock(g_opMutex);
        if (status.generation != g_startGeneration) {
            status.error = "kernel lifecycle changed during status query";
        }
    }
    ResultBuilder result(env);
    result.SetBool("ok", status.error.empty());
    if (!status.error.empty()) {
        result.SetStr("error", status.error);
    } else {
        result.SetInt("running", status.running);
        result.SetStr("version", status.version);
        result.SetStr("lastError", status.lastError);
        result.SetStr("path", status.path);
    }
    return result.Value();
}

napi_value CoreStatus(napi_env env, napi_callback_info) {
    StatusWork status;
    ReadStatus(status);
    return BuildStatusResult(env, status);
}

void ExecuteStatus(napi_env, void *data) {
    ReadStatus(*static_cast<StatusWork *>(data));
}

void CompleteStatus(napi_env env, napi_status status, void *data) {
    std::unique_ptr<StatusWork> task(static_cast<StatusWork *>(data));
    if (status != napi_ok) {
        task->error = "kernel status task did not complete";
    }
    napi_resolve_deferred(env, task->deferred, BuildStatusResult(env, *task));
    napi_delete_async_work(env, task->work);
}

napi_value CoreStatusAsync(napi_env env, napi_callback_info) {
    auto task = std::make_unique<StatusWork>();
    napi_value promise = nullptr;
    if (napi_create_promise(env, &task->deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "failed to create kernel status promise");
        return nullptr;
    }
    if (!QueueWork(env, "MihomoStatus", task, ExecuteStatus, CompleteStatus)) {
        task->error = "failed to schedule kernel status task";
        napi_resolve_deferred(env, task->deferred, BuildStatusResult(env, *task));
    }
    return promise;
}

constexpr const char *PARSER_NOT_READY =
    "{\"ok\":false,\"error\":\"subscription parser not ready\",\"providers\":[]}";
constexpr const char *PARSE_FAILED =
    "{\"ok\":false,\"error\":\"subscription parse failed\",\"providers\":[]}";
constexpr const char *INPUT_TOO_LARGE =
    "{\"ok\":false,\"error\":\"subscription input exceeds native limit (33554432 UTF-8 bytes)\",\"providers\":[]}";
constexpr const char *INPUT_EMBEDDED_NUL =
    "{\"ok\":false,\"error\":\"subscription input contains embedded NUL bytes\",\"providers\":[]}";

struct NormalizeWork : AsyncWork {
    CoreSnapshot core;
    std::string input;
    std::string output;
};

enum class NormalizeArgsResult { Ready, ParserNotReady, InvalidInput, TooLarge, EmbeddedNul };

const char *NormalizeArgsError(NormalizeArgsResult result) {
    switch (result) {
        case NormalizeArgsResult::ParserNotReady: return PARSER_NOT_READY;
        case NormalizeArgsResult::TooLarge: return INPUT_TOO_LARGE;
        case NormalizeArgsResult::EmbeddedNul: return INPUT_EMBEDDED_NUL;
        default: return PARSE_FAILED;
    }
}

NormalizeArgsResult ReadNormalizeArgs(napi_env env, napi_callback_info info, NormalizeWork &task) {
    size_t argc = 1;
    napi_value args[1] = {nullptr};
    napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
    task.core = SnapshotCore();
    if (!task.core.fnNormalize) {
        return NormalizeArgsResult::ParserNotReady;
    }
    StringArgError error = StringArgError::Invalid;
    if (argc == 0 || !GetStringArg(env, args[0], task.input, &error)) {
        if (error == StringArgError::TooLarge) {
            return NormalizeArgsResult::TooLarge;
        }
        if (error == StringArgError::EmbeddedNul) {
            return NormalizeArgsResult::EmbeddedNul;
        }
        return NormalizeArgsResult::InvalidInput;
    }
    return NormalizeArgsResult::Ready;
}

void PerformNormalize(NormalizeWork &task) {
    char *output = task.core.fnNormalize(task.input.c_str());
    task.output = output ? output : PARSE_FAILED;
    if (output && task.core.fnFree) {
        task.core.fnFree(output);
    }
}

napi_value NormalizeSubscription(napi_env env, napi_callback_info info) {
    NormalizeWork task;
    const NormalizeArgsResult argsResult = ReadNormalizeArgs(env, info, task);
    if (argsResult != NormalizeArgsResult::Ready) {
        return MakeString(env, NormalizeArgsError(argsResult));
    }
    PerformNormalize(task);
    return MakeString(env, task.output);
}

void ExecuteNormalize(napi_env, void *data) {
    PerformNormalize(*static_cast<NormalizeWork *>(data));
}

void CompleteNormalize(napi_env env, napi_status status, void *data) {
    std::unique_ptr<NormalizeWork> task(static_cast<NormalizeWork *>(data));
    napi_value result = status == napi_ok ? MakeString(env, task->output) : MakeString(env, PARSE_FAILED);
    napi_resolve_deferred(env, task->deferred, result);
    napi_delete_async_work(env, task->work);
}

napi_value NormalizeSubscriptionAsync(napi_env env, napi_callback_info info) {
    auto task = std::make_unique<NormalizeWork>();
    napi_value promise = nullptr;
    if (napi_create_promise(env, &task->deferred, &promise) != napi_ok) {
        napi_throw_error(env, nullptr, "failed to create subscription parser promise");
        return nullptr;
    }
    const NormalizeArgsResult argsResult = ReadNormalizeArgs(env, info, *task);
    if (argsResult != NormalizeArgsResult::Ready) {
        napi_resolve_deferred(env, task->deferred, MakeString(env, NormalizeArgsError(argsResult)));
    } else if (!QueueWork(env, "MihomoNormalize", task, ExecuteNormalize, CompleteNormalize)) {
        napi_resolve_deferred(env, task->deferred, MakeString(env, PARSE_FAILED));
    }
    return promise;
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
        {"coreCancelStart", nullptr, CoreCancelStart, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStop", nullptr, CoreStop, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStopAsync", nullptr, CoreStopAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStatus", nullptr, CoreStatus, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"coreStatusAsync", nullptr, CoreStatusAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"normalizeSubscription", nullptr, NormalizeSubscription, nullptr, nullptr, nullptr, napi_default, nullptr},
        {"normalizeSubscriptionAsync", nullptr, NormalizeSubscriptionAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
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

extern "C" __attribute__((constructor)) __attribute__((visibility("default"))) void RegisterMihomoModule(void) {
    napi_module_register(&g_mihomoModule);
}
