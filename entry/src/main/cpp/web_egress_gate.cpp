#include "web_egress_gate.h"
#if !defined(MUSE_OHOS_NETWORK_BINDING) || defined(MUSE_WEB_EGRESS_TEST_PRODUCTION_POLICY)
#include "web_egress_gate_test.h"
#endif

#include <arpa/inet.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>
#if defined(MUSE_OHOS_NETWORK_BINDING) && !defined(MUSE_WEB_EGRESS_TEST_OHOS_STUBS)
#include <hilog/log.h>
#include <network/netmanager/net_connection.h>
#endif
#ifdef MUSE_WEB_EGRESS_TEST_OHOS_STUBS
#define LOG_APP 0
#define LOG_INFO 0
#define LOG_WARN 0
#define OH_LOG_Print(...) 0
struct NetConn_NetHandle {
    std::int32_t netId;
};
int OH_NetConn_GetDefaultNet(NetConn_NetHandle *network);
int OH_NetConn_BindSocket(int fd, NetConn_NetHandle *network);
int OH_NetConn_GetAddrInfo(char *host, char *service, const addrinfo *hints,
    addrinfo **addresses, std::int32_t netId);
void OH_NetConn_FreeDnsResult(addrinfo *addresses);
#endif

namespace muse {
namespace {
constexpr size_t MAX_HEADER = 32768;
constexpr size_t MAX_CLIENTS = 64;
// Leave room for resolver and C++ helper frames on relay, accept and watchdog threads.
// Bound per-client relay stack reservation while retaining the resolver and
// C++ helper headroom validated by the native gate regression suite.
constexpr size_t RELAY_THREAD_STACK_BYTES = 256 * 1024;
constexpr size_t RELAY_STACK_PAGE_BYTES = 4096;
constexpr int IO_SLICE_MS = 1000;
constexpr int CONNECT_TIMEOUT_MS = 10000;
constexpr int DEFAULT_NETWORK_CHECK_MS = 50;
constexpr unsigned RELAY_DRAIN_CHUNKS = 16;
#ifndef MUSE_WEB_EGRESS_HANDOFF_WAIT_MS
#define MUSE_WEB_EGRESS_HANDOFF_WAIT_MS 12000
#endif
constexpr int HANDOFF_WAIT_MS = MUSE_WEB_EGRESS_HANDOFF_WAIT_MS;
constexpr int SEND_TIMEOUT_MS = 30000;
#ifndef MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS
// Keep quiet streams alive while bounding black-holed tunnel resources.
#define MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS 300000
#endif
constexpr int RELAY_IDLE_TIMEOUT_MS = MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS;
static_assert(RELAY_IDLE_TIMEOUT_MS > 0, "relay idle timeout must be positive");

#ifndef MUSE_OHOS_NETWORK_BINDING
std::atomic<int> testDefaultNetwork{1};
std::atomic<unsigned> testClientLimitTraces{0};
std::atomic<unsigned> testDefaultNetworkChecks{0};
std::atomic<bool> testAllowPrivateDestinations{false};
#endif

struct Route {
    uint64_t epoch = 0;
    int upstreamPort = -1; // -1 blocks; 0 is an intentional direct route.
    int directNetworkId = 0;
};

struct Gate {
    std::mutex mutex;
    int listener = -1;
    int port = 0;
    bool watchdogStarted = false;
    Route route;
    bool waitingForRoute = false;
    int pausedProxyPort = -1;
    int64_t resumeBy = 0;
    std::condition_variable routeChanged;
    unsigned loggedStages = 0;
    size_t clients = 0;
    std::unordered_set<int> sockets;
};

// Native process owner: renderer/account remounts must not destroy live routes.
Gate &State()
{
    static Gate *gate = new Gate();
    return *gate;
}

int64_t NowMs()
{
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

size_t RelayThreadStackBytes()
{
    size_t bytes = RELAY_THREAD_STACK_BYTES;
#ifdef PTHREAD_STACK_MIN
    const size_t minimum = static_cast<size_t>(PTHREAD_STACK_MIN);
    if (bytes < minimum) {
        bytes = minimum;
    }
#endif
    return (bytes + RELAY_STACK_PAGE_BYTES - 1) & ~(RELAY_STACK_PAGE_BYTES - 1);
}

bool CurrentLocked(const Gate &gate, const Route &route)
{
    return gate.route.epoch == route.epoch && gate.route.upstreamPort >= 0;
}

// No sends while approval is pending. Only an already proxied route can wait.
bool AwaitRoute(Gate &gate, std::unique_lock<std::mutex> &lock, const Route &route, int64_t deadline = INT64_MAX)
{
    while (route.upstreamPort > 0 && gate.waitingForRoute && gate.route.epoch == route.epoch &&
        gate.pausedProxyPort == route.upstreamPort) {
        const int64_t remaining = std::min(deadline, gate.resumeBy) - NowMs();
        if (remaining <= 0) {
            return false;
        }
        // A repeated pause can extend the deadline while this worker sleeps.
        gate.routeChanged.wait_for(lock, std::chrono::milliseconds(remaining));
    }
    return CurrentLocked(gate, route) && gate.route.upstreamPort == route.upstreamPort;
}

bool Current(const Route &route, int64_t deadline = INT64_MAX)
{
    Gate &gate = State();
    std::unique_lock<std::mutex> lock(gate.mutex);
    return AwaitRoute(gate, lock, route, deadline);
}

bool AllowOutbound(const Route &route, bool refreshNetwork = true);

enum class IoStage : unsigned { DNS, BIND, CONNECT, RECEIVED, HEADER, NETWORK_CHANGED };

// At most one numeric sample per stage per route. Never log a destination.
void TraceIo(const Route &route, IoStage stage, int code)
{
#ifdef MUSE_OHOS_NETWORK_BINDING
    Gate &gate = State();
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        const unsigned bit = 1U << static_cast<unsigned>(stage);
        if (!CurrentLocked(gate, route) || (gate.loggedStages & bit) != 0) {
            return;
        }
        gate.loggedStages |= bit;
    }
    OH_LOG_Print(LOG_APP, LOG_INFO, 0x4D55, "WebEgressIO",
        "epoch=%{public}llu proxy=%{public}d stage=%{public}u code=%{public}d",
        static_cast<unsigned long long>(route.epoch), route.upstreamPort > 0 ? 1 : 0,
        static_cast<unsigned>(stage), code);
#else
    (void)route;
    (void)stage;
    (void)code;
#endif
}

void TraceClientLimit(const Route &route, size_t activeClients)
{
    Gate &gate = State();
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        constexpr unsigned clientLimitStage = 1U << 6;
        if (!CurrentLocked(gate, route) || (gate.loggedStages & clientLimitStage) != 0) {
            return;
        }
        gate.loggedStages |= clientLimitStage;
    }
#ifdef MUSE_OHOS_NETWORK_BINDING
    OH_LOG_Print(LOG_APP, LOG_WARN, 0x4D55, "WebEgressLimit",
        "epoch=%{public}llu clients=%{public}u max=%{public}u",
        static_cast<unsigned long long>(route.epoch), static_cast<unsigned>(activeClients),
        static_cast<unsigned>(MAX_CLIENTS));
#else
    (void)activeClients;
    ++testClientLimitTraces;
#endif
}

bool ConfigureSocket(int fd)
{
    const int noDelay = 1;
    const int flags = fcntl(fd, F_GETFL, 0);
    return setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &noDelay, sizeof(noDelay)) == 0 &&
        flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 &&
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0;
}

void ConfigureDirectSocketLiveness(int fd)
{
#ifdef SO_KEEPALIVE
    const int enabled = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &enabled, sizeof(enabled));
#endif
#ifdef TCP_KEEPIDLE
    const int keepIdleSeconds = 30;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &keepIdleSeconds, sizeof(keepIdleSeconds));
#endif
#ifdef TCP_KEEPINTVL
    const int keepIntervalSeconds = 10;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &keepIntervalSeconds, sizeof(keepIntervalSeconds));
#endif
#ifdef TCP_KEEPCNT
    const int keepCount = 3;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &keepCount, sizeof(keepCount));
#endif
#ifdef TCP_USER_TIMEOUT
    const int userTimeoutMs = 30000;
    (void)setsockopt(fd, IPPROTO_TCP, TCP_USER_TIMEOUT, &userTimeoutMs, sizeof(userTimeoutMs));
#endif
}

void CloseSocket(int fd)
{
    if (fd < 0) {
        return;
    }
    Gate &gate = State();
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        gate.sockets.erase(fd);
        // Keep fd ownership under this lock until close; a barrier must never
        // shut down a recycled descriptor now belonging to another subsystem.
        close(fd);
    }
}

bool Wait(int fd, short events, const Route &route, int64_t deadline)
{
    while (Current(route, deadline)) {
        const int64_t remaining = deadline - NowMs();
        if (remaining <= 0) {
            return false;
        }
        pollfd pending{fd, events, 0};
        const int timeout = static_cast<int>(std::min<int64_t>(remaining, IO_SLICE_MS));
        const int result = poll(&pending, 1, timeout);
        if (result < 0) {
            if (errno == EINTR) {
                pending.revents = 0;
                continue;
            }
            return false;
        }
        if (result > 0) {
            if ((pending.revents & events) != 0) {
                return NowMs() < deadline && Current(route, deadline) && AllowOutbound(route, true);
            }
            if ((pending.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) {
                return false;
            }
        }
    }
    return false;
}

void BlockLocked(Gate &gate);

// The system can switch its default route before ArkTS receives netLost.
// Check from the relay thread, never under the gate lock or on the UI thread.
// DNS and sockets remain pinned to the approved handle even if the OS changes
// the default between this check and the following system call.
bool AllowOutbound(const Route &route, bool refreshNetwork)
{
    Gate &gate = State();
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        const bool activeRoute = CurrentLocked(gate, route) &&
            gate.route.upstreamPort == route.upstreamPort &&
            gate.route.directNetworkId == route.directNetworkId;
        const bool pausedProxyRoute = route.upstreamPort > 0 &&
            gate.route.epoch == route.epoch && gate.waitingForRoute &&
            gate.pausedProxyPort == route.upstreamPort;
        if (!activeRoute && !pausedProxyRoute) {
            return false;
        }
    }
    if (route.upstreamPort != 0) {
        return route.upstreamPort > 0;
    }
    struct NetworkCheck {
        uint64_t epoch = UINT64_MAX;
        int network = 0;
        int64_t checkedAt = 0;
    };
    thread_local NetworkCheck check;
    const int64_t now = NowMs();
    if (refreshNetwork || check.epoch != route.epoch || now - check.checkedAt >= DEFAULT_NETWORK_CHECK_MS) {
#ifdef MUSE_OHOS_NETWORK_BINDING
        NetConn_NetHandle current{};
        check.network = OH_NetConn_GetDefaultNet(&current) == 0 ? current.netId : 0;
#else
        ++testDefaultNetworkChecks;
        check.network = testDefaultNetwork.load();
#endif
        check.epoch = route.epoch;
        check.checkedAt = now;
    }
    const bool approved = check.network > 0 && check.network == route.directNetworkId;
    if (!approved) {
        TraceIo(route, IoStage::NETWORK_CHANGED, ENETDOWN);
    }
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (!CurrentLocked(gate, route) || gate.route.upstreamPort != 0 ||
        gate.route.directNetworkId != route.directNetworkId) {
        return false;
    }
    if (!approved) {
        BlockLocked(gate);
    }
    return approved;
}

bool SendAll(int fd, const char *bytes, size_t length, const Route &route)
{
    const int64_t deadline = NowMs() + SEND_TIMEOUT_MS;
    size_t sent = 0;
    while (sent < length) {
        if (!AllowOutbound(route, false)) {
            return false;
        }
        ssize_t count;
        {
            Gate &gate = State();
            std::unique_lock<std::mutex> lock(gate.mutex);
            if (!AwaitRoute(gate, lock, route)) {
                return false;
            }
            // Nonblocking send is serialized with the barrier. Once Block
            // returns, no worker with the previous epoch may send a byte.
            count = send(fd, bytes + sent, length - sent, MSG_NOSIGNAL);
        }
        if (count > 0) {
            sent += static_cast<size_t>(count);
        } else if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            if (!Wait(fd, POLLOUT, route, deadline)) {
                return false;
            }
        } else {
            return false;
        }
    }
    return true;
}

// Keep at most two nonblocking connects in this relay worker. Each socket
// remains registered with the route barrier until closed or handed to Serve.
constexpr int DIAL_STAGGER_MS = 250;
constexpr int DIAL_ROTATE_MS = 1500;

struct PendingDials {
    pollfd sockets[2]{};
    int64_t started[2]{};
    size_t count = 0;

    void Add(int fd)
    {
        started[count] = NowMs();
        sockets[count++] = {fd, POLLOUT, 0};
    }

    int Take(size_t index)
    {
        const int fd = sockets[index].fd;
        if (++index < count) {
            sockets[index - 1] = sockets[index];
            started[index - 1] = started[index];
        }
        --count;
        return fd;
    }

    ~PendingDials()
    {
        while (count > 0) {
            CloseSocket(Take(count - 1));
        }
    }
};

bool IsCoreForbiddenDirectDnsIpv4(uint32_t ip)
{
    const uint32_t a = ip >> 24;
    const uint32_t b = (ip >> 16) & 0xffU;
    return a == 0 || a == 127 || (a == 169 && b == 254) || (a >= 224 && a <= 239);
}

bool IsAllowedDirectDnsSockaddr(const sockaddr *address, socklen_t length)
{
    if (address == nullptr) {
        return false;
    }
    if (address->sa_family == AF_INET && length >= sizeof(sockaddr_in)) {
        const auto *v4 = reinterpret_cast<const sockaddr_in *>(address);
        return !IsCoreForbiddenDirectDnsIpv4(ntohl(v4->sin_addr.s_addr));
    }
    if (address->sa_family == AF_INET6 && length >= sizeof(sockaddr_in6)) {
        const auto *v6 = reinterpret_cast<const sockaddr_in6 *>(address);
        const uint8_t *b = v6->sin6_addr.s6_addr;
        const bool allZero12 = std::all_of(b, b + 12, [](uint8_t x) { return x == 0; });
        const bool unspecifiedOrLoopback = allZero12 &&
            b[12] == 0 && b[13] == 0 && b[14] == 0 && (b[15] == 0 || b[15] == 1);
        const bool mapped = std::all_of(b, b + 10, [](uint8_t x) { return x == 0; }) &&
            b[10] == 0xff && b[11] == 0xff;
        if (mapped) {
            const uint32_t ip = (static_cast<uint32_t>(b[12]) << 24) |
                (static_cast<uint32_t>(b[13]) << 16) |
                (static_cast<uint32_t>(b[14]) << 8) | b[15];
            return !IsCoreForbiddenDirectDnsIpv4(ip);
        }
        const auto ReadIpv4 = [](const uint8_t *bytes) {
            return (static_cast<uint32_t>(bytes[0]) << 24) |
                (static_cast<uint32_t>(bytes[1]) << 16) |
                (static_cast<uint32_t>(bytes[2]) << 8) | bytes[3];
        };
        const bool ipv4Compatible = allZero12;
        const bool ipv4Translated = std::all_of(b, b + 8, [](uint8_t x) { return x == 0; }) &&
            b[8] == 0xff && b[9] == 0xff && b[10] == 0 && b[11] == 0;
        const bool nat64WellKnown = b[0] == 0x00 && b[1] == 0x64 &&
            b[2] == 0xff && b[3] == 0x9b &&
            std::all_of(b + 4, b + 12, [](uint8_t x) { return x == 0; });
        const bool sixToFour = b[0] == 0x20 && b[1] == 0x02;
        const bool teredo = b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00;
        if (ipv4Compatible || ipv4Translated || nat64WellKnown || sixToFour || teredo) {
            uint32_t embedded = ReadIpv4(b + 12);
            if (sixToFour) {
                embedded = ReadIpv4(b + 2);
            } else if (teredo) {
                // Teredo stores the client IPv4 address as one's complement.
                embedded = ~embedded;
            }
            if (IsCoreForbiddenDirectDnsIpv4(embedded)) {
                return false;
            }
        }
        const bool linkLocal = b[0] == 0xfe && (b[1] & 0xc0) == 0x80;
        const bool multicast = b[0] == 0xff;
        return !unspecifiedOrLoopback && !linkLocal && !multicast;
    }
    return false;
}

bool IsDialableSockaddr(const sockaddr *address, socklen_t length, bool allowFakeIp = false);

// Alternate IPv4/IPv6 while preserving the resolver's order within each
// family. Literal addresses take the same path, without heap allocations.
struct DialOrder {
    const addrinfo *next;
    const addrinfo *other;

    explicit DialOrder(const addrinfo *list) : next(list), other(list)
    {
        while (other && other->ai_family == list->ai_family) {
            other = other->ai_next;
        }
    }

    const addrinfo *Pop()
    {
        const addrinfo *address = next;
        do {
            next = next->ai_next;
        } while (next && next->ai_family != address->ai_family);
        if (other) {
            const addrinfo *following = other;
            other = next;
            next = following;
        }
        return address;
    }
};

int DialAddresses(const addrinfo *addresses, const Route &route, bool internalProxy, bool allowFakeIp = false)
{
    const int64_t deadline = NowMs() + CONNECT_TIMEOUT_MS;
    DialOrder order(addresses);
    PendingDials pending;
    int64_t launchAt = 0;
    bool sawDialable = false;
    while ((order.next || pending.count > 0) && Current(route, deadline) && NowMs() < deadline) {
        if (order.next && (pending.count == 0 || NowMs() >= launchAt)) {
            // Do not throw away a slow first attempt just to start a second.
            // If both stall, retire only the oldest after allowing a SYN retry.
            if (pending.count == 2) {
                CloseSocket(pending.Take(0));
            }
            const addrinfo *address = nullptr;
            while (order.next) {
                const addrinfo *candidate = order.Pop();
                if (internalProxy || IsDialableSockaddr(candidate->ai_addr, candidate->ai_addrlen, allowFakeIp)) {
                    address = candidate;
                    sawDialable = true;
                    break;
                }
            }
            if (!address) {
                if (!sawDialable && pending.count == 0) {
                    TraceIo(route, IoStage::DNS, EACCES);
                }
                continue;
            }
            const int fd = socket(address->ai_family, address->ai_socktype, address->ai_protocol);
            if (fd < 0) {
                continue;
            }
            if (!ConfigureSocket(fd)) {
                close(fd);
                continue;
            }
            if (route.upstreamPort == 0) {
                ConfigureDirectSocketLiveness(fd);
            }
#ifdef MUSE_OHOS_NETWORK_BINDING
            if (route.upstreamPort == 0) {
                NetConn_NetHandle network{route.directNetworkId};
                const int bindResult = OH_NetConn_BindSocket(fd, &network);
                if (bindResult != 0) {
                    TraceIo(route, IoStage::BIND, bindResult);
                    close(fd);
                    continue;
                }
            }
#endif
            if (!AllowOutbound(route)) {
                close(fd);
                return -1;
            }
            int result;
            int error;
            {
                Gate &gate = State();
                std::lock_guard<std::mutex> lock(gate.mutex);
                if (!CurrentLocked(gate, route) || NowMs() >= deadline) {
                    close(fd);
                    return -1;
                }
                gate.sockets.insert(fd);
                // Nonblocking connect cannot cross a completed barrier.
                result = connect(fd, address->ai_addr, address->ai_addrlen);
                error = errno;
            }
            if (result < 0 && error != EINPROGRESS) {
                TraceIo(route, IoStage::CONNECT, error);
                CloseSocket(fd);
                continue;
            }
            pending.Add(fd);
            if (result == 0) {
                return AllowOutbound(route) && Current(route, deadline) && NowMs() < deadline ?
                    pending.Take(pending.count - 1) : -1;
            }
            launchAt = pending.count == 2 ? pending.started[0] + DIAL_ROTATE_MS : NowMs() + DIAL_STAGGER_MS;
        }

        // Keep the one-shot handoff deadline self-enforcing even when a
        // direct-route wait receives repeated bearer callbacks. Never slide
        // resumeBy forward; after expiry, hard-block instead of extending the
        // old request window indefinitely.
        const int64_t now = NowMs();
        int64_t wakeAt = deadline;
        if (order.next && launchAt < wakeAt) {
            wakeAt = launchAt;
        }
        if (wakeAt <= now) {
            continue;
        }
        const int timeout = static_cast<int>(std::min<int64_t>(wakeAt - now, IO_SLICE_MS));
        const int ready = poll(pending.sockets, pending.count, timeout);
        if (ready < 0) {
            if (errno == EINTR) {
                for (size_t i = 0; i < pending.count; ++i) {
                    pending.sockets[i].revents = 0;
                }
                continue;
            }
            return -1;
        }
        if (ready == 0) {
            continue;
        }
        for (size_t i = 0; i < pending.count;) {
            const pollfd &candidate = pending.sockets[i];
            if (candidate.revents == 0) {
                ++i;
                continue;
            }
            int error = 0;
            socklen_t size = sizeof(error);
            if (getsockopt(candidate.fd, SOL_SOCKET, SO_ERROR, &error, &size) != 0) {
                error = errno;
            }
            if (error == 0 && (candidate.revents & POLLOUT) != 0 &&
                (candidate.revents & (POLLERR | POLLHUP | POLLNVAL)) == 0) {
                // Exactly one transport reaches CONNECT 200 or request writes.
                return AllowOutbound(route) && Current(route, deadline) && NowMs() < deadline ?
                    pending.Take(i) : -1;
            }
            TraceIo(route, IoStage::CONNECT, error == 0 ? ECONNABORTED : error);
            CloseSocket(pending.Take(i));
            launchAt = 0; // A hard failure need not wait for the stagger.
        }
    }
    if (pending.count > 0 && NowMs() >= deadline) {
        TraceIo(route, IoStage::CONNECT, ETIMEDOUT);
    }
    return -1;
}

int Connect(const std::string &host, int port, const Route &route)
{
    if (!Current(route) || !AllowOutbound(route)) {
        return -1;
    }
    // Stack-owned literals bypass both resolvers and still use the same
    // network binding, epoch barrier and socket configuration as DNS results.
    addrinfo literal{};
    literal.ai_socktype = SOCK_STREAM;
    sockaddr_in v4{};
    sockaddr_in6 v6{};
    if (inet_pton(AF_INET, host.c_str(), &v4.sin_addr) == 1) {
        v4.sin_family = AF_INET;
        v4.sin_port = htons(port);
        literal.ai_family = AF_INET;
        literal.ai_addr = reinterpret_cast<sockaddr *>(&v4);
        literal.ai_addrlen = sizeof(v4);
        const bool internalProxy = route.upstreamPort > 0 && host == "127.0.0.1" &&
            port == route.upstreamPort;
        return DialAddresses(&literal, route, internalProxy);
    }
    const bool bracketed = host.size() >= 2 && host.front() == '[' && host.back() == ']';
    const std::string unbracketed = bracketed ? host.substr(1, host.size() - 2) : std::string();
    if (inet_pton(AF_INET6, bracketed ? unbracketed.c_str() : host.c_str(), &v6.sin6_addr) == 1) {
        v6.sin6_family = AF_INET6;
        v6.sin6_port = htons(port);
        literal.ai_family = AF_INET6;
        literal.ai_addr = reinterpret_cast<sockaddr *>(&v6);
        literal.ai_addrlen = sizeof(v6);
        return DialAddresses(&literal, route, false);
    }

    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_NUMERICSERV;
    addrinfo *addresses = nullptr;
    const std::string service = std::to_string(port);
    int resolved = -1;
#ifdef MUSE_OHOS_NETWORK_BINDING
    if (route.upstreamPort == 0) {
        std::vector<char> hostText(host.begin(), host.end());
        std::vector<char> serviceText(service.begin(), service.end());
        hostText.push_back('\0');
        serviceText.push_back('\0');
        resolved = OH_NetConn_GetAddrInfo(hostText.data(), serviceText.data(), &hints,
            &addresses, route.directNetworkId);
    } else {
        resolved = getaddrinfo(host.c_str(), service.c_str(), &hints, &addresses);
    }
#else
    resolved = getaddrinfo(host.c_str(), service.c_str(), &hints, &addresses);
#endif
    if (resolved != 0) {
        TraceIo(route, IoStage::DNS, resolved);
        return -1;
    }
    // DNS can outlive its route. Discard stale results before opening any socket.
    // Direct-mode DNS on OpenWrt/Clash fake-IP Wi-Fi returns 198.18.0.0/15;
    // loopback, LAN, metadata and literal 198.18/15 targets remain blocked.
    const int connected = Current(route) ? DialAddresses(addresses, route, false, route.upstreamPort == 0) : -1;
#ifdef MUSE_OHOS_NETWORK_BINDING
    if (route.upstreamPort == 0) {
        OH_NetConn_FreeDnsResult(addresses);
    } else {
        freeaddrinfo(addresses);
    }
#else
    freeaddrinfo(addresses);
#endif
    return connected;
}

bool ReadHeader(int client, std::string &request, size_t &headerEnd, const Route &route)
{
    const int64_t deadline = NowMs() + CONNECT_TIMEOUT_MS;
    char bytes[4096];
    while (request.size() < MAX_HEADER && Wait(client, POLLIN, route, deadline)) {
        const ssize_t count = recv(client, bytes, sizeof(bytes), 0);
        if (count > 0) {
            request.append(bytes, static_cast<size_t>(count));
            const size_t end = request.find("\r\n\r\n");
            if (end != std::string::npos) {
                headerEnd = end + 4;
                return headerEnd <= MAX_HEADER;
            }
        } else if (count == 0 || (errno != EAGAIN && errno != EINTR)) {
            return false;
        }
    }
    return false;
}

enum class AuthorityStatus { INVALID, ALLOWED, FORBIDDEN };

std::string Lower(std::string text);

bool LooksLikeObfuscatedIpv4(const std::string &host)
{
    // URL/resolver IPv4 syntaxes include decimal, octal and hex components.
    // Treat an all-numeric final label as a numeric host, as URL parsers do.
    const size_t dot = host.rfind('.');
    const std::string last = host.substr(dot == std::string::npos ? 0 : dot + 1);
    if (last.empty()) {
        return false;
    }
    if (last.find_first_not_of("0123456789") == std::string::npos) {
        return true;
    }
    return last.size() >= 2 && last[0] == '0' && (last[1] == 'x' || last[1] == 'X') &&
        last.find_first_not_of("0123456789abcdefABCDEF", 2) == std::string::npos;
}

bool IsNonPublicIpv4(const in_addr &address)
{
    const uint32_t value = ntohl(address.s_addr);
    return (value & 0xff000000U) == 0x00000000U || // 0.0.0.0/8
        (value & 0xff000000U) == 0x0a000000U || // 10.0.0.0/8
        (value & 0xffc00000U) == 0x64400000U || // 100.64.0.0/10
        (value & 0xff000000U) == 0x7f000000U || // 127.0.0.0/8
        (value & 0xffff0000U) == 0xa9fe0000U || // 169.254.0.0/16
        (value & 0xfff00000U) == 0xac100000U || // 172.16.0.0/12
        (value & 0xffffff00U) == 0xc0000000U || // 192.0.0.0/24
        (value & 0xffff0000U) == 0xc0a80000U || // 192.168.0.0/16
        (value & 0xfffe0000U) == 0xc6120000U || // 198.18.0.0/15
        (value & 0xf0000000U) == 0xe0000000U || // 224.0.0.0/4
        (value & 0xf0000000U) == 0xf0000000U;   // 240.0.0.0/4
}

bool IsNonPublicIpv6(const in6_addr &address)
{
    const unsigned char *bytes = address.s6_addr;
    const bool mapped = std::memcmp(bytes, "\0\0\0\0\0\0\0\0\0\0\xff\xff", 12) == 0;
    if (mapped) {
        in_addr mappedAddress{};
        std::memcpy(&mappedAddress.s_addr, bytes + 12, sizeof(mappedAddress.s_addr));
        return IsNonPublicIpv4(mappedAddress);
    }
    const auto hasPrefix = [](const unsigned char *value, const unsigned char *expected,
        size_t length) { return std::memcmp(value, expected, length) == 0; };
    static constexpr unsigned char ipv4CompatiblePrefix[12] = {};
    static constexpr unsigned char ipv4TranslatedPrefix[12] = {
        0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, 0, 0};
    static constexpr unsigned char nat64Prefix[12] = {
        0x00, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0};
    if (hasPrefix(bytes, ipv4CompatiblePrefix, sizeof(ipv4CompatiblePrefix)) ||
        hasPrefix(bytes, ipv4TranslatedPrefix, sizeof(ipv4TranslatedPrefix)) ||
        hasPrefix(bytes, nat64Prefix, sizeof(nat64Prefix)) ||
        (bytes[0] == 0x20 && bytes[1] == 0x02) || // 6to4 2002::/16
        (bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00) || // Teredo
        (bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8) || // documentation
        (bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2] == 0x00 && bytes[3] == 0x00 &&
            std::all_of(bytes + 4, bytes + 8, [](unsigned char byte) { return byte == 0; }))) { // discard 100::/64
        return true;
    }
    const bool loopback = std::all_of(bytes, bytes + 15,
        [](unsigned char byte) { return byte == 0; }) && bytes[15] == 1;
    return std::all_of(bytes, bytes + 16, [](unsigned char byte) { return byte == 0; }) ||
        loopback || // ::1
        (bytes[0] & 0xfeU) == 0xfcU || // fc00::/7
        (bytes[0] == 0xfeU && (bytes[1] & 0xc0U) == 0x80U) || // fe80::/10
        bytes[0] == 0xffU; // ff00::/8
}

bool IsDialableSockaddr(const sockaddr *address, socklen_t length, bool allowFakeIp)
{
    if (address == nullptr) {
        return false;
    }
#ifndef MUSE_OHOS_NETWORK_BINDING
    if (testAllowPrivateDestinations.load()) {
        return (address->sa_family == AF_INET && length >= sizeof(sockaddr_in)) ||
            (address->sa_family == AF_INET6 && length >= sizeof(sockaddr_in6));
    }
#endif
    if (allowFakeIp) {
        return IsAllowedDirectDnsSockaddr(address, length);
    }
    if (address->sa_family == AF_INET && length >= sizeof(sockaddr_in)) {
        const auto *v4 = reinterpret_cast<const sockaddr_in *>(address);
        return !IsNonPublicIpv4(v4->sin_addr);
    }
    if (address->sa_family == AF_INET6 && length >= sizeof(sockaddr_in6)) {
        const auto *v6 = reinterpret_cast<const sockaddr_in6 *>(address);
        return !IsNonPublicIpv6(v6->sin6_addr);
    }
    return false;
}

AuthorityStatus ClassifyHost(const std::string &rawHost)
{
    if (rawHost.empty() || rawHost.find('%') != std::string::npos) {
        return AuthorityStatus::INVALID;
    }
    std::string host = rawHost;
    size_t trailingDots = 0;
    while (trailingDots < host.size() && host[host.size() - trailingDots - 1] == '.') {
        ++trailingDots;
    }
    while (!host.empty() && host.back() == '.') {
        host.pop_back();
    }
    if (host.empty()) {
        return AuthorityStatus::INVALID;
    }
    const std::string lower = Lower(host);
    if (lower == "localhost" ||
        (lower.size() >= 10 && lower.compare(lower.size() - 10, 10, ".localhost") == 0)) {
        return AuthorityStatus::FORBIDDEN;
    }
    if (trailingDots > 1) {
        return AuthorityStatus::INVALID;
    }

    in_addr ipv4{};
    if (inet_pton(AF_INET, host.c_str(), &ipv4) == 1) {
        return IsNonPublicIpv4(ipv4) ? AuthorityStatus::FORBIDDEN : AuthorityStatus::ALLOWED;
    }
    in6_addr ipv6{};
    if (inet_pton(AF_INET6, host.c_str(), &ipv6) == 1) {
        return IsNonPublicIpv6(ipv6) ? AuthorityStatus::FORBIDDEN : AuthorityStatus::ALLOWED;
    }
    if (host.find(':') != std::string::npos) {
        return AuthorityStatus::INVALID;
    }
    if (LooksLikeObfuscatedIpv4(host)) {
        return AuthorityStatus::FORBIDDEN;
    }
    if (host.size() > 253) {
        return AuthorityStatus::INVALID;
    }
    size_t start = 0;
    while (start < host.size()) {
        const size_t dot = host.find('.', start);
        const size_t end = dot == std::string::npos ? host.size() : dot;
        if (end == start || end - start > 63 || host[start] == '-' || host[end - 1] == '-') {
            return AuthorityStatus::INVALID;
        }
        start = end + 1;
    }
    if (host.back() == '.') {
        return AuthorityStatus::INVALID;
    }
    return AuthorityStatus::ALLOWED;
}

bool ParseAuthority(const std::string &authority, int defaultPort, std::string &host, int &port,
    bool *forbidden = nullptr)
{
    if (authority.empty() || authority.size() > 1024) {
        return false;
    }
    std::string portText;
    const bool bracketed = authority[0] == '[';
    if (bracketed) {
        const size_t end = authority.find(']');
        if (end == std::string::npos) {
            return false;
        }
        host = authority.substr(1, end - 1);
        if (end + 1 < authority.size()) {
            if (authority[end + 1] != ':') {
                return false;
            }
            portText = authority.substr(end + 2);
            if (portText.empty()) {
                return false;
            }
        }
    } else {
        const size_t colon = authority.find(':');
        host = authority.substr(0, colon);
        if (colon != std::string::npos) {
            portText = authority.substr(colon + 1);
            if (portText.empty()) {
                return false;
            }
        }
    }
    if (host.empty() || host.find_first_not_of(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.:") != std::string::npos) {
        return false;
    }
    in6_addr ipv6{};
    if ((bracketed && inet_pton(AF_INET6, host.c_str(), &ipv6) != 1) ||
        (!bracketed && host.find(':') != std::string::npos)) {
        return false;
    }
    port = defaultPort;
    if (!portText.empty()) {
        if (portText.size() > 5 || portText.find_first_not_of("0123456789") != std::string::npos) {
            return false;
        }
        port = 0;
        for (char digit : portText) {
            port = port * 10 + (digit - '0');
        }
    }
    if (port <= 0 || port > 65535) {
        return false;
    }
    const AuthorityStatus status = ClassifyHost(host);
    if (forbidden != nullptr) {
        *forbidden = status == AuthorityStatus::FORBIDDEN;
    }
    return status == AuthorityStatus::ALLOWED;
}

std::string Lower(std::string text)
{
    for (char &letter : text) {
        if (letter >= 'A' && letter <= 'Z') {
            letter += 'a' - 'A';
        }
    }
    return text;
}

bool HasHeaderToken(const std::string &value, const std::string &token)
{
    size_t start = 0;
    while ((start = value.find_first_not_of(" \t,", start)) != std::string::npos) {
        const size_t comma = value.find(',', start);
        std::string item = value.substr(start, comma - start);
        const size_t last = item.find_last_not_of(" \t");
        if (last == std::string::npos) {
            item.clear();
        } else {
            item.resize(last + 1);
        }
        if (Lower(item) == token) {
            return true;
        }
        if (comma == std::string::npos) {
            break;
        }
        start = comma + 1;
    }
    return false;
}

bool IsTokenCharacter(unsigned char ch)
{
    return (ch >= '0' && ch <= '9') || (ch >= 'A' && ch <= 'Z') ||
        (ch >= 'a' && ch <= 'z') || ch == '!' || ch == '#' || ch == '$' ||
        ch == '%' || ch == '&' || ch == '\'' || ch == '*' || ch == '+' ||
        ch == '-' || ch == '.' || ch == '^' || ch == '_' || ch == '`' ||
        ch == '|' || ch == '~';
}

bool AllowedDirectMethod(const std::string &method)
{
    return method == "GET" || method == "HEAD" || method == "POST" || method == "PUT" ||
        method == "PATCH" || method == "DELETE" || method == "OPTIONS";
}

bool ValidHeaderValue(const std::string &value)
{
    for (unsigned char ch : value) {
        if ((ch < 0x20 && ch != '\t') || ch == 0x7f) {
            return false;
        }
    }
    return true;
}

bool ValidHeaderLines(const std::string &request, size_t lineEnd, size_t headerEnd)
{
    size_t start = lineEnd + 2;
    while (start < headerEnd - 2) {
        const size_t end = request.find("\r\n", start);
        if (end == std::string::npos) {
            return false;
        }
        const std::string line = request.substr(start, end - start);
        const size_t colon = line.find(':');
        if (colon == std::string::npos || colon == 0) {
            return false;
        }
        for (size_t i = 0; i < colon; ++i) {
            if (!IsTokenCharacter(static_cast<unsigned char>(line[i]))) {
                return false;
            }
        }
        if (!ValidHeaderValue(line.substr(colon + 1))) {
            return false;
        }
        start = end + 2;
    }
    return start == headerEnd - 2;
}

bool ValidRequestTarget(const std::string &target)
{
    if (target.empty()) {
        return false;
    }
    for (unsigned char ch : target) {
        if (ch <= 0x20 || ch >= 0x7f) {
            return false;
        }
    }
    return true;
}

bool DirectRequest(const std::string &request, size_t headerEnd, std::string &host,
    int &port, bool &tunnel, std::string &forward, bool &forbidden, bool proxyMode = false)
{
    forbidden = false;
    const size_t lineEnd = request.find("\r\n");
    const size_t space = request.find(' ');
    const size_t version = request.find(' ', space == std::string::npos ? 0 : space + 1);
    if (space == std::string::npos || version == std::string::npos || version >= lineEnd ||
        lineEnd == std::string::npos || space > 32 ||
        request.substr(version + 1, lineEnd - version - 1) != "HTTP/1.1") {
        return false;
    }
    if (headerEnd > request.size() || headerEnd < lineEnd + 4 ||
        request.compare(headerEnd - 4, 4, "\r\n\r\n") != 0) {
        return false;
    }
    if (!ValidHeaderLines(request, lineEnd, headerEnd)) {
        return false;
    }
    const std::string method = request.substr(0, space);
    const std::string target = request.substr(space + 1, version - space - 1);
    if (method.empty() || method.size() > 32 || !ValidRequestTarget(target)) {
        return false;
    }
    for (unsigned char ch : method) {
        if (!IsTokenCharacter(ch)) {
            return false;
        }
    }
    std::string headers;
    std::string hostAuthority;
    bool hostSeen = false;
    bool connectionSeen = false;
    bool connectionUpgrade = false;
    bool websocket = false;
    size_t start = lineEnd + 2;
    while (start < headerEnd - 2) {
        const size_t end = request.find("\r\n", start);
        if (end == std::string::npos) {
            return false;
        }
        const std::string line = request.substr(start, end - start);
        const size_t colon = line.find(':');
        const std::string value = line.substr(colon + 1);
        const std::string name = Lower(line.substr(0, colon));
        if (name == "host") {
            if (hostSeen) {
                return false;
            }
            hostSeen = true;
            const size_t first = value.find_first_not_of(" \t");
            const size_t last = value.find_last_not_of(" \t");
            hostAuthority = first == std::string::npos ? "" : value.substr(first, last - first + 1);
        }
        if (name == "connection") {
            if (connectionSeen) {
                return false;
            }
            connectionSeen = true;
            connectionUpgrade = connectionUpgrade || HasHeaderToken(value, "upgrade");
        } else if (name == "upgrade") {
            websocket = websocket || HasHeaderToken(value, "websocket");
        } else if (name != "proxy-connection" && name != "proxy-authorization") {
            headers += line + "\r\n";
        }
        start = end + 2;
    }
    // Some upstream parsers use Host even for absolute-form requests. Validate
    // both authorities before any bytes reach that parser.
    if (hostSeen) {
        std::string headerHost;
        int headerPort = 0;
        if (!ParseAuthority(hostAuthority, 80, headerHost, headerPort, &forbidden)) {
            return false;
        }
    }
    tunnel = method == "CONNECT";
    if (tunnel) {
        return ParseAuthority(target, 443, host, port, &forbidden);
    }
    if (!proxyMode && !AllowedDirectMethod(method)) {
        return false;
    }
    const bool wsTarget = Lower(target.substr(0, 5)) == "ws://";
    std::string resource;
    if (target == "*" || (proxyMode && target[0] == '/')) {
        if ((target == "*" && method != "OPTIONS") ||
            !ParseAuthority(hostAuthority, 80, host, port, &forbidden)) {
            return false;
        }
        resource = target;
    } else {
        const std::string lowerTarget = Lower(target);
        const bool secureTarget = proxyMode && (lowerTarget.compare(0, 8, "https://") == 0 ||
            lowerTarget.compare(0, 6, "wss://") == 0);
        if (!wsTarget && lowerTarget.compare(0, 7, "http://") != 0 && !secureTarget) {
            return false;
        }
        const size_t authorityStart = target.find("://") + 3;
        const size_t pathStart = target.find_first_of("/?", authorityStart);
        const size_t authorityEnd = pathStart == std::string::npos ? target.size() : pathStart;
        if (!ParseAuthority(target.substr(authorityStart, authorityEnd - authorityStart),
            secureTarget ? 443 : 80, host, port, &forbidden)) {
            return false;
        }
        resource = pathStart == std::string::npos ? "/" : target.substr(pathStart);
        if (resource[0] == '?') {
            resource = "/" + resource;
        }
    }
    forward = method + " " + (proxyMode ? target : resource) + " HTTP/1.1\r\n" + headers;
    if (connectionUpgrade) {
        if (method != "GET" || !websocket) {
            return false;
        }
        forward += "Connection: Upgrade\r\nUpgrade: websocket\r\n\r\n";
    } else {
        if (wsTarget) {
            return false;
        }
        // One destination per plain HTTP connection, including at Mihomo:
        // a later keep-alive request must not introduce an unchecked target.
        forward += "Connection: close\r\n\r\n";
    }
    forward += request.substr(headerEnd);
    return true;
}

bool DirectRequest(const std::string &request, size_t headerEnd, std::string &host,
    int &port, bool &tunnel, std::string &forward)
{
    bool forbidden = false;
    return DirectRequest(request, headerEnd, host, port, tunnel, forward, forbidden);
}

bool Relay(int client, int upstream, const Route &route)
{
    char buffer[16384];
    bool observedReply = false;
    const int sockets[2] = {client, upstream};
    pollfd pending[2] = {{client, POLLIN, 0}, {upstream, POLLIN, 0}};
    int64_t idleDeadline = NowMs() + RELAY_IDLE_TIMEOUT_MS;
    while ((pending[0].fd >= 0 || pending[1].fd >= 0) && Current(route)) {
        const int64_t remaining = idleDeadline - NowMs();
        const int timeout = remaining > 0 ? static_cast<int>(std::min<int64_t>(remaining, INT_MAX)) : 0;
        const int count = poll(pending, 2, timeout);
        if (count < 0 && errno != EINTR) {
            return false;
        }
        if (count < 0) {
            for (pollfd &item : pending) {
                item.revents = 0;
            }
            continue;
        }
        if (count == 0) {
            if (NowMs() < idleDeadline) {
                continue;
            }
            Gate &gate = State();
            std::unique_lock<std::mutex> lock(gate.mutex);
            if (!gate.waitingForRoute) {
                return false;
            }
            if (!AwaitRoute(gate, lock, route)) {
                return false;
            }
            // The pause watchdog owns the deadline while a route is held.
            idleDeadline = NowMs() + RELAY_IDLE_TIMEOUT_MS;
            continue;
        }
        // Always revalidate on poll wake. Drain a bounded burst per direction
        // so large streams share one OS query while local cuts stay synchronous.
        if (!AllowOutbound(route)) {
            return false;
        }
        for (size_t i = 0; i < 2; i++) {
            if ((pending[i].revents & (POLLIN | POLLHUP)) != 0) {
                for (unsigned chunk = 0; chunk < RELAY_DRAIN_CHUNKS; ++chunk) {
                    const ssize_t read = recv(pending[i].fd, buffer, sizeof(buffer), 0);
                    const bool wouldBlock = read < 0 && (errno == EAGAIN || errno == EWOULDBLOCK);
                    if ((read < 0 && errno == EINTR) || (wouldBlock && !(pending[i].revents & POLLHUP))) {
                        break;
                    }
                    const int peer = sockets[1 - i];
                    if (read == 0 || wouldBlock) {
                        // Stop polling this read half. The peer may still have a full response to send.
                        pending[i].fd = -1;
                        Gate &gate = State();
                        std::unique_lock<std::mutex> lock(gate.mutex);
                        if (!AwaitRoute(gate, lock, route)) {
                            return false;
                        }
                        if (shutdown(peer, SHUT_WR) != 0) {
                            return false;
                        }
                        break;
                    }
                    if (read < 0) {
                        return false;
                    }
                    if (!SendAll(peer, buffer, static_cast<size_t>(read), route)) {
                        return false;
                    }
                    idleDeadline = NowMs() + RELAY_IDLE_TIMEOUT_MS;
                    if (i == 1 && !observedReply) {
                        observedReply = true;
                        TraceIo(route, IoStage::RECEIVED, 0);
                    }
                }
            } else if ((pending[i].revents & (POLLERR | POLLNVAL)) != 0) {
                return false;
            }
        }
    }
    return true;
}

void DrainClientInput(int client)
{
    constexpr int DRAIN_TIMEOUT_MS = 1000;
    const int64_t deadline = NowMs() + DRAIN_TIMEOUT_MS;
    char buffer[16384];
    while (NowMs() < deadline) {
        const int64_t remaining = deadline - NowMs();
        pollfd pending{client, POLLIN, 0};
        const int result = poll(&pending, 1, static_cast<int>(std::min<int64_t>(remaining, IO_SLICE_MS)));
        if (result < 0) {
            if (errno == EINTR) {
                continue;
            }
            return;
        }
        if (result == 0) {
            return;
        }
        if ((pending.revents & (POLLERR | POLLNVAL)) != 0) {
            return;
        }
        if ((pending.revents & (POLLIN | POLLHUP)) == 0) {
            return;
        }
        while (NowMs() < deadline) {
            const ssize_t received = recv(client, buffer, sizeof(buffer), 0);
            if (received > 0) {
                continue;
            }
            if (received == 0) {
                return;
            }
            if (errno == EINTR) {
                continue;
            }
            if (errno != EAGAIN && errno != EWOULDBLOCK) {
                return;
            }
            break;
        }
    }
}

void SendForbidden(int client, const Route &route)
{
    static constexpr char response[] =
        "HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
    SendAll(client, response, sizeof(response) - 1, route);
}

void Serve(int client, Route route)
{
    int upstream = -1;
    // Only sockets accepted AFTER the synchronous cut may wait. No DNS,
    // connect, read or write occurs until the same epoch gets a route.
    if (route.upstreamPort < 0) {
        Gate &gate = State();
        std::unique_lock<std::mutex> lock(gate.mutex);
        const int64_t deadline = NowMs() + HANDOFF_WAIT_MS;
        while (gate.waitingForRoute && gate.route.epoch == route.epoch) {
            const int64_t remaining = (gate.resumeBy > 0 ? gate.resumeBy : deadline) - NowMs();
            if (remaining <= 0) {
                break;
            }
            gate.routeChanged.wait_for(lock, std::chrono::milliseconds(remaining));
        }
        if (CurrentLocked(gate, route)) {
            route = gate.route;
        }
    }
    std::string request;
    size_t headerEnd = 0;
    if (route.upstreamPort >= 0 && ReadHeader(client, request, headerEnd, route)) {
        std::string host;
        std::string forward;
        int port = 0;
        bool tunnel = false;
        bool forbidden = false;
        if (!DirectRequest(request, headerEnd, host, port, tunnel, forward, forbidden,
            route.upstreamPort > 0)) {
            if (forbidden) {
                SendForbidden(client, route);
            } else {
                TraceIo(route, IoStage::HEADER, EPROTO);
            }
        } else if (route.upstreamPort > 0) {
            // This loopback address is an upstream transport, never a client target.
            upstream = Connect("127.0.0.1", route.upstreamPort, route);
            if (tunnel) {
                forward = request;
            }
        } else {
            upstream = Connect(host, port, route);
            if (upstream >= 0 && tunnel) {
                const std::string established = "HTTP/1.1 200 Connection Established\r\n\r\n";
                if (!SendAll(client, established.data(), established.size(), route)) {
                    CloseSocket(upstream);
                    upstream = -1;
                }
                forward = request.substr(headerEnd);
            }
        }
        if (upstream >= 0 && SendAll(upstream, forward.data(), forward.size(), route)) {
            const bool relayOk = Relay(client, upstream, route);
            // Signal the end of the response even if the upstream reset while
            // the browser was still uploading a request.
            const int shutdownResult = shutdown(client, SHUT_WR);
            if (!relayOk || shutdownResult != 0) {
                shutdown(upstream, SHUT_RDWR);
            }
            DrainClientInput(client);
        }
    }
    CloseSocket(upstream);
    CloseSocket(client);
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    gate.clients--;
}

struct RelayJob {
    int client;
    Route route;
};

void *RelayThreadMain(void *argument)
{
    std::unique_ptr<RelayJob> job(static_cast<RelayJob *>(argument));
    Serve(job->client, job->route);
    return nullptr;
}

bool StartDetachedThread(void *(*entry)(void *), void *argument)
{
    pthread_attr_t attributes;
    if (pthread_attr_init(&attributes) != 0) {
        return false;
    }
    bool started = false;
    if (pthread_attr_setstacksize(&attributes, RelayThreadStackBytes()) == 0 &&
        pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED) == 0) {
        pthread_t thread;
        started = pthread_create(&thread, &attributes, entry, argument) == 0;
    }
    pthread_attr_destroy(&attributes);
    return started;
}

bool StartRelayThread(int client, const Route &route)
{
    RelayJob *job = new (std::nothrow) RelayJob{client, route};
    if (job == nullptr || !StartDetachedThread(RelayThreadMain, job)) {
        delete job;
        return false;
    }
    return true;
}

void AcceptLoop(int listener)
{
    while (true) {
        pollfd pending{listener, POLLIN, 0};
        const int ready = poll(&pending, 1, -1);
        if (ready < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }
        if (ready == 0) {
            continue;
        }
        if ((pending.revents & (POLLERR | POLLNVAL | POLLHUP)) != 0) {
            break;
        }
        Gate &gate = State();
        Route route;
        int client = -1;
        bool accepted = false;
        int acceptError = 0;
        bool clientLimitReached = false;
        size_t activeClients = 0;
        uint64_t acceptEpoch = 0;
        {
            std::lock_guard<std::mutex> lock(gate.mutex);
            acceptEpoch = gate.route.epoch;
            route = gate.route;
        }
        client = accept(listener, nullptr, nullptr);
        if (client < 0) {
            acceptError = errno;
        } else {
            std::lock_guard<std::mutex> lock(gate.mutex);
            if (gate.route.epoch == acceptEpoch &&
                (gate.route.upstreamPort >= 0 || gate.waitingForRoute) && gate.clients < MAX_CLIENTS &&
                ConfigureSocket(client)) {
                route = gate.route;
                gate.sockets.insert(client);
                gate.clients++;
                accepted = true;
            } else if (gate.route.epoch == acceptEpoch && gate.clients >= MAX_CLIENTS) {
                clientLimitReached = true;
                activeClients = gate.clients;
                route = gate.route;
            }
        }
        if (client < 0) {
            if (acceptError == EBADF || acceptError == ENOTSOCK) {
                break;
            }
            if (acceptError != EINTR && acceptError != EAGAIN && acceptError != EWOULDBLOCK) {
                // Resource exhaustion (EMFILE/ENFILE) leaves the listener readable.
                // Back off outside the mutex so a synchronous cut can still run.
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
            }
            continue;
        }
        if (!accepted) {
            if (clientLimitReached) {
                TraceClientLimit(route, activeClients);
            }
            close(client);
            continue;
        }
        if (!StartRelayThread(client, route)) {
            CloseSocket(client);
            std::lock_guard<std::mutex> lock(gate.mutex);
            gate.clients--;
        }
    }
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (gate.listener == listener) {
        gate.listener = -1;
        gate.port = 0;
        BlockLocked(gate);
        close(listener);
    }
}

void BlockLocked(Gate &gate)
{
    gate.pausedProxyPort = -1;
    gate.resumeBy = 0;
    gate.route.epoch++;
    gate.route.upstreamPort = -1;
    gate.route.directNetworkId = 0;
    gate.waitingForRoute = false;
    gate.loggedStages = 0;
    gate.routeChanged.notify_all();
    for (int fd : gate.sockets) {
        // Workers retain close ownership; shutdown immediately tears down
        // both legs, including CONNECT/WebSocket/SSE tunnels.
        shutdown(fd, SHUT_RDWR);
    }
    // Retire handshakes already queued before the route epoch changed. This is
    // bounded and nonblocking; the accept worker performs its main accept outside
    // this mutex and rejects connections captured against a stale epoch.
    for (size_t i = 0; gate.listener >= 0 && i < 128; ++i) {
        const int pending = accept(gate.listener, nullptr, nullptr);
        if (pending < 0) {
            break;
        }
        close(pending);
    }
}
void PauseWatchdog()
{
    Gate &gate = State();
    std::unique_lock<std::mutex> lock(gate.mutex);
    while (true) {
        gate.routeChanged.wait(lock, [&] { return gate.waitingForRoute; });
        while (gate.waitingForRoute) {
            const int64_t remaining = gate.resumeBy - NowMs();
            if (remaining <= 0) {
                BlockLocked(gate);
                break;
            }
            gate.routeChanged.wait_for(lock, std::chrono::milliseconds(remaining), [&] {
                return !gate.waitingForRoute;
            });
        }
    }
}

void *AcceptThreadMain(void *)
{
    Gate &gate = State();
    int listener;
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        listener = gate.listener;
    }
    AcceptLoop(listener);
    return nullptr;
}

void *PauseWatchdogThreadMain(void *)
{
    PauseWatchdog();
    return nullptr;
}

} // namespace

#ifndef MUSE_OHOS_NETWORK_BINDING
namespace testing {
bool ConfigureGateSocketForTest(int fd)
{
    return ConfigureSocket(fd);
}

static Route SnapshotRoute()
{
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    return gate.route;
}

void SetDefaultNetworkForTest(int network)
{
    testDefaultNetwork = network;
}

void SetAllowPrivateDestinationsForTest(bool allow)
{
    testAllowPrivateDestinations = allow;
}

bool SendAllForTest(int fd, const char *bytes, size_t length)
{
    const Route route = SnapshotRoute();
    return route.upstreamPort >= 0 && SendAll(fd, bytes, length, route);
}

bool DirectRequestForTest(const std::string &request, std::string &host, int &port,
    bool &tunnel, std::string &forward)
{
    const size_t marker = request.find("\r\n\r\n");
    return marker != std::string::npos && DirectRequest(request, marker + 4, host, port, tunnel, forward);
}

int DirectNetworkIdForTest()
{
    return SnapshotRoute().directNetworkId;
}

unsigned ClientLimitTracesForTest()
{
    return testClientLimitTraces.load();
}

unsigned DefaultNetworkChecksForTest()
{
    return testDefaultNetworkChecks.load();
}

bool AllowOutboundForTest(bool refreshNetwork)
{
    return AllowOutbound(SnapshotRoute(), refreshNetwork);
}

size_t RelayThreadStackBytesForTest()
{
    return RelayThreadStackBytes();
}

int HandoffWaitMsForTest()
{
    return HANDOFF_WAIT_MS;
}

bool WaitForTest(int fd, int timeoutMs)
{
    return Wait(fd, POLLIN, SnapshotRoute(), NowMs() + timeoutMs);
}

bool ConnectForTest(const std::string &host, int port)
{
    const int fd = Connect(host, port, SnapshotRoute());
    CloseSocket(fd);
    return fd >= 0;
}
} // namespace testing
#endif

#ifdef MUSE_WEB_EGRESS_TEST_PRODUCTION_POLICY
namespace testing {
void SetAllowPrivateDestinationsForTest(bool)
{
}

bool ConnectForTest(const std::string &host, int port)
{
    Gate &gate = State();
    Route route;
    {
        std::lock_guard<std::mutex> lock(gate.mutex);
        route = gate.route;
    }
    const int fd = Connect(host, port, route);
    CloseSocket(fd);
    return fd >= 0;
}
}
#endif

int EnsureWebEgressGate()
{
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (gate.listener >= 0) {
        return gate.port;
    }
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0 || !ConfigureSocket(fd)) {
        if (fd >= 0) {
            close(fd);
        }
        return 0;
    }
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    address.sin_port = 0;
    socklen_t size = sizeof(address);
    if (bind(fd, reinterpret_cast<sockaddr *>(&address), sizeof(address)) != 0 ||
        listen(fd, 64) != 0 ||
        getsockname(fd, reinterpret_cast<sockaddr *>(&address), &size) != 0) {
        close(fd);
        return 0;
    }
    // Start the process-lifetime watchdog first. A listener is never exposed
    // unless its pause deadline owner exists, so startup failure stays closed.
    if (!gate.watchdogStarted) {
        if (!StartDetachedThread(PauseWatchdogThreadMain, nullptr)) {
            close(fd);
            return 0;
        }
        gate.watchdogStarted = true;
    }
    gate.listener = fd;
    gate.port = ntohs(address.sin_port);
    // A failed accept worker has not acquired ownership, so this thread may
    // safely close the listener. Once started, only AcceptLoop closes it.
    if (!StartDetachedThread(AcceptThreadMain, nullptr)) {
        gate.listener = -1;
        gate.port = 0;
        close(fd);
        return 0;
    }
    return gate.port;
}

void BlockWebEgressGate(bool handoff)
{
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (handoff && (gate.route.upstreamPort > 0 || gate.pausedProxyPort > 0)) {
        // A repeated raw network callback can arrive while the first handoff
        // is still waiting for its replacement route. Keep the original
        // tunnel and only extend the bounded pause window; BlockLocked() here
        // would tear down every active stream during a normal bearer switch.
        if (gate.route.upstreamPort > 0) {
            gate.pausedProxyPort = gate.route.upstreamPort;
            gate.route.upstreamPort = -1;
        }
        const int64_t now = NowMs();
        if (gate.resumeBy <= 0 || now >= gate.resumeBy) {
            BlockLocked(gate);
            return;
        }
        gate.waitingForRoute = true;
        gate.routeChanged.notify_all();
        return;
    }
    if (handoff && gate.waitingForRoute && gate.pausedProxyPort <= 0) {
        gate.resumeBy = NowMs() + HANDOFF_WAIT_MS;
        gate.routeChanged.notify_all();
        return;
    }
    BlockLocked(gate);
    gate.waitingForRoute = handoff;
    gate.resumeBy = handoff ? NowMs() + HANDOFF_WAIT_MS : 0;
    gate.routeChanged.notify_all();
}

bool OpenWebEgressGate(int upstreamPort, int directNetworkId)
{
    Gate &gate = State();
    std::lock_guard<std::mutex> lock(gate.mutex);
    if (gate.listener < 0 || upstreamPort < 0 || upstreamPort > 65535 ||
        upstreamPort == gate.port || (upstreamPort == 0 && directNetworkId <= 0)) {
        BlockLocked(gate);
        return false;
    }
    if (gate.route.upstreamPort != upstreamPort ||
        (upstreamPort == 0 && gate.route.directNetworkId != directNetworkId)) {
        if (!gate.waitingForRoute || gate.resumeBy <= 0 || NowMs() >= gate.resumeBy ||
            (gate.pausedProxyPort > 0 && gate.pausedProxyPort != upstreamPort)) {
            BlockLocked(gate);
        }
        gate.pausedProxyPort = -1;
        gate.route.upstreamPort = upstreamPort;
        gate.route.directNetworkId = upstreamPort == 0 ? directNetworkId : 0;
        gate.waitingForRoute = false;
        gate.routeChanged.notify_all();
    }
    return true;
}
} // namespace muse
