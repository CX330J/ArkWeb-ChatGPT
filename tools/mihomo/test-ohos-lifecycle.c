/*
 * Native OHOS proxy-core fixture. Uses only synthetic configuration and
 * loopback ports 19780/19781; every outbound is REJECT.
 *
 * Run on a device/emulator with two arguments:
 *   <absolute libmihomo_core.so> <existing fixture directory>
 *
 * The directory must not contain lifecycle-valid.yaml/lifecycle-invalid.yaml
 * or lifecycle-state. All core state is isolated before the Go library loads.
 * A successful run validates the C ABI and listener lifecycle, not the app's
 * Web egress gate or an Internet proxy route. The Go library stays loaded
 * until process exit.
 */
#define _POSIX_C_SOURCE 200809L
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

typedef int (*InitFn)(char *);
typedef int (*OpFn)(void);
typedef char *(*StringFn)(void);
typedef void (*FreeFn)(void *);

static int listening(int port)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_port = htons((unsigned short)port);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int connected = connect(fd, (struct sockaddr *)&address, sizeof(address));
    int saved_errno = errno;
    close(fd);
    if (connected == 0) return 1;
    return saved_errno == ECONNREFUSED ? 0 : -1;
}

static int wait_listener(int port, int expected)
{
    const struct timespec delay = {0, 20000000};
    for (int attempt = 0; attempt < 150; attempt++) {
        int state = listening(port);
        if (state == expected) return 1;
        if (state < 0) return 0;
        nanosleep(&delay, NULL);
    }
    return 0;
}

static int write_new_file(const char *path, const char *text)
{
    FILE *file = fopen(path, "wx");
    if (file == NULL) return 0;
    int ok = fputs(text, file) >= 0;
    if (fclose(file) != 0) ok = 0;
    return ok;
}

static int controller_version(void)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return 0;
    const struct timeval timeout = {2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_port = htons(19781);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return 0;
    }
    const char request[] = "GET /version HTTP/1.1\r\nHost: 127.0.0.1\r\n"
        "Authorization: Bearer local-fixture-only\r\nConnection: close\r\n\r\n";
    if (send(fd, request, sizeof(request) - 1, 0) != sizeof(request) - 1) {
        close(fd);
        return 0;
    }
    char response[4096];
    size_t used = 0;
    while (used < sizeof(response) - 1) {
        ssize_t received = recv(fd, response + used, sizeof(response) - 1 - used, 0);
        if (received <= 0) break;
        used += (size_t)received;
    }
    close(fd);
    response[used] = '\0';
    return strstr(response, "200 OK") != NULL &&
        strstr(response, "v1.19.34-muse-cellular") != NULL;
}

#define REQUIRE(condition, label) do { \
    if (!(condition)) { \
        fprintf(stderr, "{\"ok\":false,\"check\":\"%s\"}\n", label); \
        if (stop != NULL) stop(); \
        return 1; \
    } \
    checks++; \
} while (0)

int main(int argc, char **argv)
{
    OpFn stop = NULL;
    int checks = 0;
    if (argc != 3 || argv[1][0] != '/' || argv[2][0] != '/') {
        fprintf(stderr, "usage: test-ohos-lifecycle <absolute core library> <fixture directory>\n");
        return 2;
    }
    REQUIRE(listening(19780) == 0 && listening(19781) == 0, "fixture ports unused");
    char valid[1024];
    char invalid[1024];
    char state[1024];
    char core_home[1024];
    int length = snprintf(valid, sizeof(valid), "%s/lifecycle-valid.yaml", argv[2]);
    REQUIRE(length > 0 && (size_t)length < sizeof(valid), "valid fixture path");
    length = snprintf(invalid, sizeof(invalid), "%s/lifecycle-invalid.yaml", argv[2]);
    REQUIRE(length > 0 && (size_t)length < sizeof(invalid), "invalid fixture path");
    length = snprintf(state, sizeof(state), "%s/lifecycle-state", argv[2]);
    REQUIRE(length > 0 && (size_t)length < sizeof(state), "state fixture path");
    length = snprintf(core_home, sizeof(core_home), "%s/mihomo", state);
    REQUIRE(length > 0 && (size_t)length < sizeof(core_home), "core home fixture path");
    REQUIRE(mkdir(state, 0700) == 0, "create exclusive state directory");
    REQUIRE(mkdir(core_home, 0700) == 0, "create exclusive core home directory");
    REQUIRE(setenv("HOME", state, 1) == 0 &&
        setenv("XDG_CONFIG_HOME", state, 1) == 0 &&
        setenv("SAFE_PATHS", argv[2], 1) == 0 &&
        setenv("SKIP_SAFE_PATH_CHECK", "false", 1) == 0 &&
        chdir(state) == 0, "isolate core state before dlopen");
    REQUIRE(write_new_file(valid,
        "mixed-port: 19780\nallow-lan: false\nbind-address: 127.0.0.1\n"
        "mode: rule\nlog-level: warning\nipv6: false\n"
        "external-controller: 127.0.0.1:19781\nsecret: local-fixture-only\n"
        "geo-auto-update: false\n"
        "profile:\n  store-selected: false\n  store-fake-ip: false\n"
        "dns:\n  enable: false\nproxies: []\nproxy-groups: []\n"
        "rules:\n  - MATCH,REJECT\n"), "create exclusive valid fixture");
    REQUIRE(write_new_file(invalid, "proxies: [{invalid]\n"), "create exclusive invalid fixture");
    void *handle = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
    if (handle == NULL) fprintf(stderr, "dlopen diagnostic: %s\n", dlerror());
    REQUIRE(handle != NULL, "dlopen");
    InitFn init = (InitFn)dlsym(handle, "MihomoInit");
    OpFn start = (OpFn)dlsym(handle, "MihomoStart");
    stop = (OpFn)dlsym(handle, "MihomoStop");
    OpFn running = (OpFn)dlsym(handle, "MihomoIsRunning");
    StringFn version = (StringFn)dlsym(handle, "MihomoVersion");
    StringFn last_error = (StringFn)dlsym(handle, "MihomoLastError");
    FreeFn release = (FreeFn)dlsym(handle, "MihomoFree");
    REQUIRE(init && start && stop && running && version && last_error && release &&
        dlsym(handle, "MihomoNormalizeSubscription"), "eight required C ABI exports");
    char *text = version();
    int version_ok = text && strcmp(text, "ohos-mihomo-socks") == 0;
    if (text) release(text);
    REQUIRE(version_ok, "C ABI version");
    REQUIRE(running() == 0, "initial stopped state");
    REQUIRE(init(invalid) < 0, "malformed config rejected");
    text = last_error();
    int error_present = text && text[0] != '\0';
    if (text) release(text);
    REQUIRE(error_present, "malformed config diagnostic");
    REQUIRE(running() == 0, "rejected config remains stopped");
    REQUIRE(init(valid) == 0, "valid config initializes");
    REQUIRE(start() == 0 && running() == 1, "first start");
    REQUIRE(wait_listener(19780, 1) && wait_listener(19781, 1), "loopback listeners ready");
    REQUIRE(controller_version(), "authenticated controller version");
    REQUIRE(start() == 0 && running() == 1, "idempotent start");
    REQUIRE(stop() == 0 && running() == 0, "first stop");
    REQUIRE(wait_listener(19780, 0), "mixed listener closes");
    REQUIRE(stop() == 0, "idempotent stop");
    REQUIRE(init(valid) == 0 && start() == 0 && running() == 1, "restart");
    REQUIRE(wait_listener(19780, 1) && controller_version(), "restart listeners and controller");
    REQUIRE(stop() == 0 && running() == 0 && wait_listener(19780, 0), "final stop");
    printf("{\"ok\":true,\"checks\":%d,\"network\":\"loopback only; MATCH,REJECT\","
        "\"scope\":\"C ABI and listener lifecycle\"}\n", checks);
    return 0;
}
