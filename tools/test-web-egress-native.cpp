// Loopback-only integration tests. No account, internet or proxy credentials.
#include "web_egress_gate.h"
#include "web_egress_gate_test.h"
#include <arpa/inet.h>
#include <dirent.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <atomic>
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstdlib>
#include <iostream>
#include <string>
#include <thread>
#include <vector>

#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
#ifdef MUSE_WEB_EGRESS_TEST_PRODUCTION_POLICY
static int dialAttempts = 0;
#endif
extern "C" int __real_connect(int, const sockaddr *, socklen_t);
extern "C" int __wrap_connect(int fd, const sockaddr *address, socklen_t length)
{
#ifdef MUSE_WEB_EGRESS_TEST_PRODUCTION_POLICY
    ++dialAttempts;
#endif
    if (address->sa_family == AF_INET && length >= sizeof(sockaddr_in) &&
        (ntohl(reinterpret_cast<const sockaddr_in *>(address)->sin_addr.s_addr) >> 24) == 127) {
        return __real_connect(fd, address, length);
    }
    if (address->sa_family == AF_INET6 && length >= sizeof(sockaddr_in6) &&
        IN6_IS_ADDR_LOOPBACK(&reinterpret_cast<const sockaddr_in6 *>(address)->sin6_addr)) {
        return __real_connect(fd, address, length);
    }
    errno = EACCES;
    return -1;
}
#endif

#ifdef MUSE_WEB_EGRESS_TEST_PRODUCTION_POLICY
struct NetConn_NetHandle {
    int32_t netId;
};

static int32_t defaultNetwork = 1;
static int32_t resolvedNetwork = -1;
static int32_t boundNetwork = -1;
static int releasedResults = 0;
#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
static bool switchDuringBind = false;
#endif

int OH_NetConn_GetDefaultNet(NetConn_NetHandle *network)
{
    network->netId = defaultNetwork;
    return defaultNetwork > 0 ? 0 : ENETDOWN;
}

int OH_NetConn_BindSocket(int, NetConn_NetHandle *network)
{
    boundNetwork = network->netId;
#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
    if (switchDuringBind) {
        defaultNetwork++;
        return 0;
    }
#endif
    return EACCES;
}

int OH_NetConn_GetAddrInfo(char *host, char *service, addrinfo *hints,
    addrinfo **addresses, int32_t networkId)
{
    resolvedNetwork = networkId;
    if (std::string(host) == "empty.test") {
        *addresses = nullptr;
        return 0;
    }
    if (std::string(host) != "policy.test") {
        return EAI_NONAME;
    }
    addrinfo numeric = *hints;
    numeric.ai_flags |= AI_NUMERICHOST;
    return getaddrinfo("198.18.0.8", service, &numeric, addresses);
}

int OH_NetConn_FreeDnsResult(addrinfo *addresses)
{
    releasedResults++;
    freeaddrinfo(addresses);
    return 0;
}

namespace muse::testing {
bool ConnectForTest(const std::string &host, int port);
void SetAllowPrivateDestinationsForTest(bool allow);
}

int main()
{
    const int listener = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (listener < 0 || bind(listener, reinterpret_cast<sockaddr *>(&address), sizeof(address)) != 0 ||
        listen(listener, 8) != 0) {
        std::cerr << "FAIL production fixture listener" << std::endl;
        return 1;
    }
    socklen_t addressSize = sizeof(address);
    if (getsockname(listener, reinterpret_cast<sockaddr *>(&address), &addressSize) != 0) {
        std::cerr << "FAIL production fixture port" << std::endl;
        return 1;
    }
    const int upstreamPort = ntohs(address.sin_port);
    muse::testing::SetAllowPrivateDestinationsForTest(false);
    if (muse::EnsureWebEgressGate() <= 0 || !muse::OpenWebEgressGate(upstreamPort, 0) ||
        !muse::testing::ConnectForTest("127.0.0.1", upstreamPort)) {
        std::cerr << "FAIL production proxy loopback upstream allowed" << std::endl;
        return 1;
    }
    const int accepted = accept(listener, nullptr, nullptr);
    if (accepted < 0) {
        std::cerr << "FAIL production proxy connection accepted" << std::endl;
        return 1;
    }
    close(accepted);
    std::cout << "PASS production proxy loopback upstream allowed" << std::endl;
    const int aliasListener = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in aliasAddress{};
    aliasAddress.sin_family = AF_INET;
    aliasAddress.sin_addr.s_addr = htonl(INADDR_LOOPBACK + 1);
    aliasAddress.sin_port = htons(static_cast<uint16_t>(upstreamPort));
    if (aliasListener < 0 ||
        bind(aliasListener, reinterpret_cast<sockaddr *>(&aliasAddress), sizeof(aliasAddress)) != 0 ||
        listen(aliasListener, 1) != 0) {
        std::cerr << "FAIL production alias loopback fixture" << std::endl;
        return 1;
    }
    if (muse::testing::ConnectForTest("127.0.0.2", upstreamPort)) {
        std::cerr << "FAIL production non-literal loopback address rejected" << std::endl;
        return 1;
    }
    close(aliasListener);
    std::cout << "PASS production non-literal loopback address rejected" << std::endl;
    if (muse::testing::ConnectForTest("127.0.0.1", upstreamPort + 1)) {
        std::cerr << "FAIL production proxy wrong loopback port rejected" << std::endl;
        return 1;
    }
    std::cout << "PASS production proxy wrong loopback port rejected" << std::endl;
#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
    if (muse::testing::ConnectForTest("192.0.2.1", upstreamPort) ||
        muse::testing::ConnectForTest("policy.test", upstreamPort) ||
        muse::testing::ConnectForTest("[::1]", upstreamPort) ||
        dialAttempts != 1 || resolvedNetwork != -1 || boundNetwork != -1) {
        std::cerr << "FAIL production proxy must not attempt an origin dial" << std::endl;
        return 1;
    }
    std::cout << "PASS production proxy rejects non-ingress addresses before connect" << std::endl;
#endif
    if (!muse::OpenWebEgressGate(0, 1)) {
        std::cerr << "FAIL production direct route opened" << std::endl;
        return 1;
    }
    for (const auto &target : std::vector<std::pair<std::string, int>>{
        {"127.0.0.1", upstreamPort}, {"169.254.169.254", 80},
        {"198.18.0.1", 80}, {"10.0.0.1", 80}, {"::1", upstreamPort}}) {
        if (muse::testing::ConnectForTest(target.first, target.second)) {
            std::cerr << "FAIL production direct private target rejected: " << target.first << std::endl;
            return 1;
        }
        std::cout << "PASS production direct private target rejected: " << target.first << std::endl;
    }
    defaultNetwork = 0;
    if (muse::testing::ConnectForTest("policy.test", 443) || resolvedNetwork != -1 || boundNetwork != -1) {
        std::cerr << "FAIL missing default must block before DNS" << std::endl;
        return 1;
    }
    defaultNetwork = 1;
    if (muse::testing::ConnectForTest("policy.test", 443) || resolvedNetwork != -1) {
        std::cerr << "FAIL a restored default cannot revive DIRECT approval" << std::endl;
        return 1;
    }
    std::cout << "PASS lost default revokes DIRECT until an explicit reopen" << std::endl;
    defaultNetwork = 23;
    if (!muse::OpenWebEgressGate(0, 23) || muse::testing::ConnectForTest("missing.test", 443) ||
        resolvedNetwork != 23 || muse::testing::ConnectForTest("empty.test", 443) ||
        boundNetwork != -1 || releasedResults != 0) {
        std::cerr << "FAIL production DNS failure must not lead to a dial" << std::endl;
        return 1;
    }
    std::cout << "PASS production resolver receives only the approved network ID" << std::endl;
#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
    if (muse::testing::ConnectForTest("policy.test", 443) || resolvedNetwork != 23 || boundNetwork != 23 ||
        releasedResults != 1 || dialAttempts != 1) {
        std::cerr << "FAIL production bind failure must not fall back to an unbound socket" << std::endl;
        return 1;
    }
    std::cout << "PASS production bind failure releases DNS without unbound fallback" << std::endl;
    switchDuringBind = true;
    if (muse::testing::ConnectForTest("policy.test", 443) || defaultNetwork != 24 ||
        releasedResults != 2 || dialAttempts != 1) {
        std::cerr << "FAIL production default change during bind must stop connect" << std::endl;
        return 1;
    }
    defaultNetwork = 23;
    resolvedNetwork = -1;
    if (muse::testing::ConnectForTest("policy.test", 443) || resolvedNetwork != -1 || dialAttempts != 1) {
        std::cerr << "FAIL production bind drift must revoke the stale route" << std::endl;
        return 1;
    }
    std::cout << "PASS default-network drift during bind prevents connect" << std::endl;
#endif
    close(listener);
    muse::BlockWebEgressGate();
    return 0;
}
#else
namespace muse::testing {
bool WaitForTest(int fd, int timeoutMs);
bool ConnectForTest(const std::string &host, int port);
}

// Link with --wrap=getaddrinfo. Only this fixture name maps to loopback;
// production authority validation stays enabled for every integration request.
extern "C" int __real_getaddrinfo(const char *, const char *, const addrinfo *, addrinfo **);
#ifdef MUSE_WEB_EGRESS_TEST_DNS
// Also link with --wrap=freeaddrinfo,--wrap=socket for DNS fault injection.
std::atomic<int> lookups{0};
std::atomic<int> freedResults{0};
thread_local int socketsCreated = 0;
extern "C" int __real_socket(int, int, int);
extern "C" int __wrap_socket(int family, int type, int protocol)
{
    ++socketsCreated;
    return __real_socket(family, type, protocol);
}

namespace {
int ResolveCandidates(const char *host, const char *service, const addrinfo *hints, addrinfo **addresses);
}
#endif
extern "C" int __wrap_getaddrinfo(const char *host, const char *service, const addrinfo *hints, addrinfo **result)
{
#ifdef MUSE_WEB_EGRESS_TEST_DNS
    ++lookups;
#endif
    const std::string name(host);
    if (name == "gate-echo.test") {
        return __real_getaddrinfo("127.0.0.1", service, hints, result);
    }
#ifdef MUSE_WEB_EGRESS_TEST_DNS
    if (name != "echo.test" && name != "stale.test" && name != "move.test") {
        return ResolveCandidates(host, service, hints, result);
    }
    const int status = __real_getaddrinfo("127.0.0.1", service, hints, result);
    if (name == "move.test") {
        muse::testing::SetDefaultNetworkForTest(2);
    }
    if (name == "stale.test") {
        muse::BlockWebEgressGate();
    }
    return status;
#else
    return __real_getaddrinfo(host, service, hints, result);
#endif
}

#ifdef MUSE_WEB_EGRESS_TEST_DNS
extern "C" void __real_freeaddrinfo(addrinfo *);
extern "C" void __wrap_freeaddrinfo(addrinfo *result)
{
    ++freedResults;
    __real_freeaddrinfo(result);
}
#endif

#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
// Linux-only fault injection. Link with -Wl,--wrap=pthread_create,--wrap=poll,--wrap=accept.
std::atomic<int> failCreateAt{0};
std::atomic<int> pollFailure{0};
std::atomic<bool> exhaustDescriptors{false};
thread_local int interruptedFd = -1;
thread_local int firstTimeout = -1;
thread_local int retryTimeout = -1;
thread_local int lateReadyFd = -1;
extern "C" int __real_pthread_create(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *);
extern "C" int __wrap_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
    void *(*entry)(void *), void *arg)
{
    if (failCreateAt > 0 && --failCreateAt == 0) {
        return EAGAIN;
    }
    return __real_pthread_create(thread, attr, entry, arg);
}

extern "C" int __real_poll(pollfd *, nfds_t, int);
extern "C" int __wrap_poll(pollfd *fds, nfds_t count, int timeout)
{
    if (count == 1 && lateReadyFd >= 0 && fds[0].fd == lateReadyFd) {
        lateReadyFd = -1;
        usleep(80000);
        fds[0].revents = POLLIN;
        return 1;
    }
    if (count == 1 && interruptedFd >= 0 && fds[0].fd == interruptedFd) {
        if (firstTimeout < 0) {
            firstTimeout = timeout;
            usleep(40000);
            fds[0].revents = POLLIN;
            errno = EINTR;
            return -1;
        }
        retryTimeout = timeout;
        interruptedFd = -1;
    }
    if (count == 1 && timeout == -1 && pollFailure != 0) {
        fds[0].revents = static_cast<short>(pollFailure.exchange(0));
        return 1;
    }
    return __real_poll(fds, count, timeout);
}

extern "C" int __real_accept(int, sockaddr *, socklen_t *);
extern "C" int __wrap_accept(int fd, sockaddr *addr, socklen_t *size)
{
    if (exhaustDescriptors && (fcntl(fd, F_GETFL, 0) & O_NONBLOCK) && exhaustDescriptors.exchange(false)) {
        errno = EMFILE;
        return -1;
    }
    return __real_accept(fd, addr, size);
}
#endif

namespace {
void Require(bool condition, const char *name)
{
    if (!condition) {
        std::cerr << "FAIL " << name << std::endl;
        std::exit(1);
    }
    std::cout << "PASS " << name << std::endl;
}

int Dial(int port)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    timeval timeout{2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    if (connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

std::string Read(int fd)
{
    char buffer[4096];
    const ssize_t length = recv(fd, buffer, sizeof(buffer), 0);
    return length > 0 ? std::string(buffer, static_cast<size_t>(length)) : "";
}

bool Send(int fd, const std::string &text)
{
    return send(fd, text.data(), text.size(), MSG_NOSIGNAL) == static_cast<ssize_t>(text.size());
}

std::string ReadUntil(int fd, const std::string &marker)
{
    std::string result;
    while (result.find(marker) == std::string::npos && result.size() < 32768) {
        const std::string part = Read(fd);
        if (part.empty()) {
            break;
        }
        result += part;
    }
    return result;
}

bool SendAll(int fd, const char *data, size_t length)
{
    size_t sent = 0;
    while (sent < length) {
        const ssize_t count = send(fd, data + sent, length - sent, MSG_NOSIGNAL);
        if (count > 0) {
            sent += static_cast<size_t>(count);
        } else if (count < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

bool ReceiveExact(int fd, char *data, size_t length)
{
    size_t received = 0;
    while (received < length) {
        const ssize_t count = recv(fd, data + received, length - received, 0);
        if (count > 0) {
            received += static_cast<size_t>(count);
        } else if (count < 0 && errno == EINTR) {
            continue;
        } else {
            return false;
        }
    }
    return true;
}

const std::string HALF_CLOSE_REPLY(128 * 1024, 'r');

struct FixtureServer {
    int port = 0;
    std::atomic<int> accepted{0};
    std::atomic<size_t> payloadBytes{0};
    std::atomic<bool> releaseReset{false};
    std::atomic<bool> resetIssued{false};
    std::atomic<bool> holdResponses{false};
    std::atomic<bool> releaseResponses{true};
    std::atomic<bool> invalidHttpPersistence{false};
    // Lives until test process exits, like the production gate owner.
    explicit FixtureServer(bool proxy, bool resetAfterHandshake = false, bool responseAfterEof = false)
    {
        const int listener = socket(AF_INET, SOCK_STREAM, 0);
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        socklen_t size = sizeof(addr);
        Require(bind(listener, reinterpret_cast<sockaddr *>(&addr), size) == 0 &&
            listen(listener, 32) == 0 &&
            getsockname(listener, reinterpret_cast<sockaddr *>(&addr), &size) == 0,
            "fixture listener");
        port = ntohs(addr.sin_port);
        std::thread([this, listener, proxy, resetAfterHandshake, responseAfterEof]() {
            while (true) {
                const int client = accept(listener, nullptr, nullptr);
                if (client < 0) {
                    continue;
                }
                accepted++;
                std::thread([this, client, proxy, resetAfterHandshake, responseAfterEof]() {
                    if (proxy) {
                        std::string header;
                        while (header.find("\r\n\r\n") == std::string::npos) {
                            const std::string part = Read(client);
                            if (part.empty()) {
                                close(client);
                                return;
                            }
                            header += part;
                        }
                        if (header.compare(0, 8, "CONNECT ") != 0 &&
                            header.find("\r\nConnection: close\r\n") == std::string::npos) {
                            invalidHttpPersistence = true;
                        }
                        if (!Send(client, "HTTP/1.1 200 Connection Established\r\n\r\n")) {
                            close(client);
                            return;
                        }
                        if (resetAfterHandshake) {
                            const int receiveBuffer = 4096;
                            setsockopt(client, SOL_SOCKET, SO_RCVBUF, &receiveBuffer,
                                sizeof(receiveBuffer));
                            while (!releaseReset.load()) {
                                usleep(1000);
                            }
                            linger reset{1, 0};
                            resetIssued = setsockopt(client, SOL_SOCKET, SO_LINGER, &reset,
                                sizeof(reset)) == 0;
                            close(client);
                            return;
                        }
                    }
                    while (true) {
                        const std::string part = Read(client);
                        payloadBytes += part.size();
                        if (part.empty()) {
                            break;
                        }
                        if (!responseAfterEof) {
                            while (holdResponses && !releaseResponses) { usleep(1000); }
                            if (!Send(client, part)) { break; }
                        }
                    }
                    if (responseAfterEof) {
                        SendAll(client, HALF_CLOSE_REPLY.data(), HALF_CLOSE_REPLY.size());
                    }
                    close(client);
                }).detach();
            }
        }).detach();
    }
};

int Tunnel(int gate, const std::string &authority)
{
    const int client = Dial(gate);
    if (client < 0) {
        return -1;
    }
    const std::string request = "CONNECT " + authority + " HTTP/1.1\r\nHost: " + authority + "\r\n\r\n";
    if (!Send(client, request) || Read(client).find("200 Connection Established") == std::string::npos) {
        close(client);
        return -1;
    }
    return client;
}

#ifdef MUSE_WEB_EGRESS_TEST_DNS
void SetTimeouts(int fd)
{
    timeval timeout{2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
}

bool ReceiveMatches(int fd, const std::string &expected)
{
    std::string actual(expected.size(), '\0');
    return ReceiveExact(fd, actual.data(), actual.size()) && actual == expected;
}

bool AtEof(int fd)
{
    char byte;
    return recv(fd, &byte, 1, 0) == 0;
}

int Listen(int &port)
{
    const int listener = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t size = sizeof(addr);
    Require(bind(listener, reinterpret_cast<sockaddr *>(&addr), size) == 0 &&
        listen(listener, 32) == 0 &&
        getsockname(listener, reinterpret_cast<sockaddr *>(&addr), &size) == 0,
        "fixture listener");
    port = ntohs(addr.sin_port);
    return listener;
}

int AcceptPeer(int listener)
{
    pollfd pending{listener, POLLIN, 0};
    const int peer = poll(&pending, 1, 2000) > 0 ? accept(listener, nullptr, nullptr) : -1;
    Require(peer >= 0, "origin received a connection");
    SetTimeouts(peer);
    return peer;
}

// An unaccepted, full loopback listen queue leaves new SYNs pending, with
// no external DNS or traffic. Bind a second address without listening to
// distinguish an immediate refusal from a stalled first address.
int LocalSocket(const char *address, int port)
{
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (fd < 0 || inet_pton(AF_INET, address, &addr.sin_addr) != 1 ||
        bind(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0) {
        if (fd >= 0) { close(fd); }
        return -1;
    }
    return fd;
}

int CountDescriptors()
{
    DIR *directory = opendir("/proc/self/fd");
    if (!directory) { return -1; }
    int count = 0;
    while (readdir(directory)) { ++count; }
    closedir(directory);
    return count;
}

bool WaitForDescriptors(int baseline)
{
    for (int i = 0; i < 200; ++i) {
        if (CountDescriptors() == baseline) { return true; }
        usleep(5000);
    }
    return false;
}

std::atomic<int> dialLookups{0};

int ResolveCandidates(const char *host, const char *service, const addrinfo *hints, addrinfo **addresses)
{
    const std::string name(host);
    const char *slow = "127.0.0.2";
    const char *closed = "127.0.0.3";
    const char *fast = "127.0.0.1";
    std::vector<const char *> order;
    if (name == "evil.test") { order = {fast, "10.0.0.1", "::1"}; }
    else if (name == "evil-floor.test") { order = {fast, "::1"}; }
    else if (name.rfind("plan1-allow-", 0) == 0) {
        const std::vector<const char *> allowMatrix = {
            "198.18.0.8", "198.20.0.1", "100.64.0.1", "10.0.0.1", "172.16.0.1",
            "192.168.1.1", "240.0.0.1", "fc00::1"
        };
        const size_t index = static_cast<size_t>(std::atoi(name.substr(name.find_last_of('-') + 1).c_str()));
        if (index >= allowMatrix.size()) { return EAI_NONAME; }
        order = {allowMatrix[index]};
    }
    else if (name.rfind("plan1-block-", 0) == 0) {
        const std::vector<const char *> blockMatrix = {
            "0.0.0.0", "127.0.0.1", "127.0.0.2", "169.254.169.254", "224.0.0.1",
            "::", "::1", "fe80::1", "ff02::1",
            "::ffff:127.0.0.1", "::ffff:169.254.169.254", "::ffff:0.0.0.1",
            "::7f00:1", "::ffff:0:7f00:1", "64:ff9b::7f00:1", "2002:7f00:1::",
            "2001:0::80ff:fffe"
        };
        const size_t index = static_cast<size_t>(std::atoi(name.substr(name.find_last_of('-') + 1).c_str()));
        if (index >= blockMatrix.size()) { return EAI_NONAME; }
        order = {blockMatrix[index]};
    }
    else if (name == "single.invalid") { order = {fast}; }
    else if (name == "race.invalid") { order = {slow, fast}; }
    else if (name == "rotate.invalid") { order = {slow, slow, fast}; }
    else if (name == "dual.invalid") { order = {slow, slow, "::1"}; }
    else if (name == "refused.invalid") { order = {closed, fast}; }
    else if (name == "fail.invalid") { order = {closed, closed}; }
    else if (name == "stall.invalid") { order = {slow, slow}; }
    else if (name == "first.invalid") { order = {fast, fast}; }
    else { return EAI_NONAME; }
    addrinfo local = *hints;
    local.ai_family = AF_UNSPEC;
    local.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV;
    *addresses = nullptr;
    addrinfo **tail = addresses;
    for (const char *address : order) {
        const int code = __real_getaddrinfo(address, service, &local, tail);
        if (code != 0) {
            if (*addresses) { freeaddrinfo(*addresses); }
            *addresses = nullptr;
            return code;
        }
        while (*tail) { tail = &(*tail)->ai_next; }
    }
    ++dialLookups;
    return 0;
}

void CheckDialRace(int gate, FixtureServer &echo)
{
    // Existing fixtures may still be finishing their last half-close.
    muse::BlockWebEgressGate();
    usleep(80000);
    const int baseline = CountDescriptors();
    Require(baseline > 0 && muse::OpenWebEgressGate(0, 1), "DIAL clean descriptor baseline and approved route");
    const int slow = LocalSocket("127.0.0.2", echo.port);
    const int refused = LocalSocket("127.0.0.3", echo.port);
    Require(slow >= 0 && refused >= 0 && listen(slow, 0) == 0, "DIAL loopback-only secondary addresses");
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(echo.port);
    inet_pton(AF_INET, "127.0.0.2", &addr.sin_addr);
    std::vector<int> fillers;
    bool stalled = false;
    for (int i = 0; i < 5 && !stalled; ++i) {
        const int fd = socket(AF_INET, SOCK_STREAM, 0);
        fillers.push_back(fd);
        if (fd < 0 || !muse::testing::ConfigureGateSocketForTest(fd)) { break; }
        if (connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0) { continue; }
        if (errno != EINPROGRESS) { break; }
        pollfd pending{fd, POLLOUT, 0};
        stalled = poll(&pending, 1, 100) == 0;
    }
    Require(stalled, "DIAL first loopback address reproducibly stalls instead of refusing");
    const std::string suffix = ":" + std::to_string(echo.port);
    const auto millis = []() {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count();
    };
    for (const char *name : {"single.invalid", "first.invalid", "refused.invalid"}) {
        const int before = echo.accepted.load();
        const auto start = millis();
        const int client = Tunnel(gate, name + suffix);
        Require(client >= 0 && Send(client, "one") && Read(client) == "one" &&
            echo.accepted == before + 1 && millis() - start < 1000, "DIAL one winner after success or refusal");
        close(client);
    }
    const int before = echo.accepted.load();
    const size_t payloadBefore = echo.payloadBytes.load();
    int clients[3]{};
    const auto start = millis();
    const std::string request = "CONNECT race.invalid" + suffix + " HTTP/1.1\r\n\r\npayload";
    for (int &client : clients) {
        client = Dial(gate);
        Require(client >= 0 && Send(client, request), "DIAL simultaneous cold CONNECT with buffered payload");
    }
    const std::string expected = "HTTP/1.1 200 Connection Established\r\n\r\npayload";
    for (int client : clients) {
        std::string reply(expected.size(), '\0');
        Require(ReceiveExact(client, reply.data(), reply.size()) && reply == expected,
            "DIAL stalled first address cannot starve the reachable second address");
        close(client);
    }
    const auto elapsed = millis() - start;
    std::cout << "DIAL three parallel CONNECTs completed in " << elapsed << " ms\n";
    Require(elapsed >= 180 && elapsed < 1800 && echo.accepted == before + 3 &&
        echo.payloadBytes == payloadBefore + 21, "DIAL staggered fallback sends each buffered payload exactly once");

    const int rotated = Tunnel(gate, "rotate.invalid" + suffix);
    Require(rotated >= 0 && Send(rotated, "third") && Read(rotated) == "third",
        "DIAL two stalled candidates do not starve a third");
    close(rotated);
    const int v6 = socket(AF_INET6, SOCK_STREAM, 0);
    sockaddr_in6 loop6{};
    loop6.sin6_family = AF_INET6;
    loop6.sin6_addr = in6addr_loopback;
    loop6.sin6_port = htons(echo.port);
    Require(v6 >= 0 && bind(v6, reinterpret_cast<sockaddr *>(&loop6), sizeof(loop6)) == 0 &&
        listen(v6, 2) == 0, "DIAL IPv6 alternate on the same service port");
    const auto dualStart = millis();
    const int dual = Tunnel(gate, "dual.invalid" + suffix);
    const int dualPeer = AcceptPeer(v6);
    Require(dual >= 0 && millis() - dualStart < 1200 && Send(dual, "dual") && ReceiveMatches(dualPeer, "dual"),
        "DIAL IPv6 is tried before a second stalled IPv4 address");
    close(dualPeer);
    close(dual);
    close(v6);

    int resetPort;
    const int cut = Listen(resetPort);
    const int once = Tunnel(gate, "first.invalid:" + std::to_string(resetPort));
    const int oncePeer = AcceptPeer(cut);
    Require(once >= 0 && Send(once, "sent once") && ReceiveMatches(oncePeer, "sent once"),
        "DIAL selected tunnel accepted application bytes");
    linger reset{1, 0};
    Require(setsockopt(oncePeer, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset)) == 0,
        "DIAL prepare upstream reset after CONNECT 200");
    close(oncePeer);
    pollfd replay{cut, POLLIN, 0};
    Require(AtEof(once) && poll(&replay, 1, 350) == 0,
        "DIAL no reconnection or replay after the selected peer resets");
    close(once);
    close(cut);

    const int successful = echo.accepted.load();
    Require(Tunnel(gate, "fail.invalid" + suffix) < 0 && echo.accepted == successful,
        "DIAL all addresses refused without any alternate route");
    for (bool changeNetwork : {false, true}) {
        const int lookups = dialLookups.load();
        const int client = Dial(gate);
        Require(client >= 0 && Send(client, request), "DIAL start protected cancellation");
        for (int i = 0; i < 200 && dialLookups == lookups; ++i) { usleep(1000); }
        Require(dialLookups > lookups, "DIAL cancellation follows resolution");
        usleep(40000);
        if (changeNetwork) {
            muse::testing::SetDefaultNetworkForTest(2);
        } else {
            muse::BlockWebEgressGate();
            Require(muse::OpenWebEgressGate(0, 1), "DIAL immediate same-network reopen creates a new epoch");
        }
        pollfd recheck{client, POLLIN, 0};
        Require(poll(&recheck, 1, 1400) > 0 && Read(client).empty() && echo.accepted == successful,
            changeNetwork ? "DIAL changed default rejects all backup dials" :
            "DIAL revoked epoch never launches the next dial or sends CONNECT 200");
        close(client);
        muse::testing::SetDefaultNetworkForTest(1);
        Require(muse::OpenWebEgressGate(0, 1), "DIAL restore approved route after cancellation");
    }
    const int blocked = Dial(gate);
    Require(blocked >= 0 && Send(blocked, "CONNECT stall.invalid" + suffix + " HTTP/1.1\r\n\r\n"),
        "DIAL stage two pending connects");
    usleep(380000);
    muse::BlockWebEgressGate();
    Require(Read(blocked).empty() && echo.accepted == successful, "DIAL cancellation closes both pending sockets");
    close(blocked);
    for (int fd : fillers) { close(fd); }
    close(refused);
    close(slow);
    Require(WaitForDescriptors(baseline), "DIAL no descriptor leak after success, failure, cancellation and network change");
    Require(lookups == freedResults, "DIAL all DNS lists released after fallback or cancellation");
    Require(muse::OpenWebEgressGate(0, 1), "DIAL restore approved route after the race fixtures");
}

#endif

void TestWaitDeadline()
{
    int pair[2];
    Require(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "create quiet wait sockets");
#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
    interruptedFd = pair[0];
#endif
    const auto start = std::chrono::steady_clock::now();
    const bool ready = muse::testing::WaitForTest(pair[0], 150);
    const auto elapsed = std::chrono::steady_clock::now() - start;
    Require(!ready && elapsed >= std::chrono::milliseconds(140) && elapsed < std::chrono::milliseconds(450),
        "150 ms wait expires without a one-second poll overshoot");
#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
    Require(firstTimeout > 0 && firstTimeout <= 150 && retryTimeout > 0 && retryTimeout <= firstTimeout - 35,
        "EINTR retries with only the remaining poll budget");
    lateReadyFd = pair[0];
    Require(!muse::testing::WaitForTest(pair[0], 40),
        "wait rejects readiness reported after the deadline");
#endif
    Require(Send(pair[1], "x") && !muse::testing::WaitForTest(pair[0], 0) &&
        muse::testing::WaitForTest(pair[0], 150), "expired wait skips even a ready socket");
    close(pair[0]);
    close(pair[1]);
}

const std::vector<std::string> BLOCKED_TARGETS = {
    "localhost", "LOCALHOST.", "localhost..", "foo.localhost", "Foo.LoCaLhOsT.", "foo.localhost....",
    "0.0.0.0", "0.255.255.255", "10.0.0.1", "10.255.255.255",
    "100.64.0.1", "100.127.255.255", "127.0.0.1", "127.255.255.255",
    "169.254.169.254", "169.254.255.255", "172.16.0.1", "172.31.255.255",
    "192.0.0.1", "192.0.0.255", "192.168.1.1", "192.168.255.255",
    "198.18.0.1", "198.19.255.255", "224.0.0.1", "239.255.255.255",
    "240.0.0.1", "255.255.255.255", "127.0.0.1.",
    "2130706433", "0x7f000001", "0X7F000001", "127.1", "127.0.1",
    "0177.0.0.1", "127.000.0.1", "0x7f.0.0.1", "127.0x0.0.1", "127.0.0.0x1",
    "127.0.0.0x", "010.010.010.010", "8.8.8", "134744072", "0x08080808",
    "[::]", "[::1]", "[fc00::1]", "[fdff::1]", "[fe80::1]", "[febf::1]", "[ff02::1]",
    "[::ffff:127.0.0.1]", "[::ffff:7f00:1]", "[::FFFF:c0a8:101]", "[::ffff:a9fe:a9fe]",
    "[::ffff:0.0.0.0]", "[::ffff:10.0.0.1]", "[::ffff:100.64.0.1]", "[::ffff:172.16.0.1]",
    "[::ffff:192.0.0.1]", "[::ffff:198.18.0.1]", "[::ffff:224.0.0.1]", "[::ffff:240.0.0.1]",
    "[::7f00:1]", "[::ffff:0:7f00:1]", "[64:ff9b::7f00:1]", "[2002:7f00:1::]",
    "[2001:0:7f00:1::]", "[2001:db8::1]", "[100::1]", "[100:0:0:0::1]"
};

const std::vector<std::string> PUBLIC_TARGETS = {
    "chatgpt.com", "auth.openai.com", "example.com", "CHATGPT.COM.", "foo-localhost.com",
    "0xface.example.com", "8.8.8.8", "9.255.255.255", "11.0.0.0", "100.63.255.255",
    "100.128.0.0", "126.255.255.255", "128.0.0.0", "169.253.255.255", "169.255.0.0",
    "172.15.255.255", "172.32.0.0", "192.0.1.1", "192.167.255.255", "192.169.0.0",
    "198.17.255.255", "198.20.0.0", "223.255.255.255", "[2001:4860:4860::8888]",
    "[2001:4860::1]", "[::ffff:8.8.8.8]", "[::ffff:808:808]"
};

void TestDirectRequestPolicy()
{
    std::string host;
    int port = 0;
    bool tunnel = false;
    std::string forward;
    const std::string prefix = " http://example.test/path HTTP/1.1\r\nHost: example.test\r\n\r\n";
    for (const char *method : {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"}) {
        const std::string request = std::string(method) + prefix;
        Require(muse::testing::DirectRequestForTest(request, host, port, tunnel, forward) &&
            !tunnel && host == "example.test" && port == 80,
            "direct request accepts an allowlisted HTTP method");
    }
    for (const char *method : {"TRACE", "CONNECTX", "get", "BAD@METHOD"}) {
        const std::string request = std::string(method) + prefix;
        Require(!muse::testing::DirectRequestForTest(request, host, port, tunnel, forward),
            "direct request rejects methods outside the allowlist");
    }
    const std::string controlTarget = "GET http://example.test/a\x01" "b HTTP/1.1\r\n"
        "Host: example.test\r\n\r\n";
    Require(!muse::testing::DirectRequestForTest(controlTarget, host, port, tunnel, forward),
        "direct request rejects control bytes in the request target");

    const std::string wsHeaders = " HTTP/1.1\r\nHost: example.test\r\n"
        "Connection: keep-alive, Upgrade\r\nUpgrade: WebSocket\r\n\r\n";
    const std::string wsGet = "GET ws://example.test/socket" + wsHeaders;
    Require(muse::testing::DirectRequestForTest(wsGet, host, port, tunnel, forward) &&
        host == "example.test" && port == 80 &&
        forward.find("GET /socket HTTP/1.1\r\n") == 0 &&
        forward.find("Connection: Upgrade\r\nUpgrade: websocket\r\n") != std::string::npos,
        "ws scheme is forwarded only as a canonical GET WebSocket upgrade");
    const std::string upperWsGet = "GET WS://example.test/socket" + wsHeaders;
    Require(muse::testing::DirectRequestForTest(upperWsGet, host, port, tunnel, forward) &&
        host == "example.test" && port == 80 && forward.find("GET /socket HTTP/1.1\r\n") == 0,
        "WebSocket absolute-form scheme is case-insensitive");
    const std::string duplicateConnection =
        "GET http://example.test/socket HTTP/1.1\r\nHost: example.test\r\n"
        "Connection: Upgrade\r\ncOnNeCtIoN: keep-alive\r\nUpgrade: websocket\r\n\r\n";
    Require(!muse::testing::DirectRequestForTest(duplicateConnection, host, port, tunnel, forward),
        "duplicate Connection fields are rejected case-insensitively");
    Require(!muse::testing::DirectRequestForTest("GET ws://example.test/socket HTTP/1.1\r\n"
        "Host: example.test\r\n\r\n", host, port, tunnel, forward),
        "ws scheme requires a WebSocket upgrade");
    Require(!muse::testing::DirectRequestForTest("POST http://example.test/path" + wsHeaders,
        host, port, tunnel, forward), "non-GET methods cannot request protocol upgrade");
    const std::string optionsStar = "OPTIONS * HTTP/1.1\r\nHost: example.test\r\n\r\n";
    Require(muse::testing::DirectRequestForTest(optionsStar, host, port, tunnel, forward) &&
        host == "example.test" && port == 80 &&
        forward.find("OPTIONS * HTTP/1.1\r\nHost: example.test\r\nConnection: close\r\n\r\n") == 0,
        "OPTIONS asterisk-form is forwarded with its Host authority");

    for (const char *header : {"Bad Header: value", "Bad@: value", "NoColon", " Foo: value"}) {
        const std::string request = std::string("GET http://example.test/path HTTP/1.1\r\n") +
            header + "\r\n\r\n";
        Require(!muse::testing::DirectRequestForTest(request, host, port, tunnel, forward),
            "direct request rejects malformed header names and missing colons");
    }
    const std::string badValue = "GET http://example.test/path HTTP/1.1\r\nX-Test: a\x01" "b\r\n\r\n";
    Require(!muse::testing::DirectRequestForTest(badValue, host, port, tunnel, forward),
        "direct request rejects control bytes in header values");
    const std::string connect = "CONNECT example.test:443 HTTP/1.1\r\nHost: example.test\r\n\r\n";
    Require(muse::testing::DirectRequestForTest(connect, host, port, tunnel, forward) &&
        tunnel && host == "example.test" && port == 443,
        "direct CONNECT remains available for HTTPS tunnels");
    Require(!muse::testing::DirectRequestForTest("CONNECT example.test:443 HTTP/1.1\r\n"
        "Bad Header: value\r\n\r\n", host, port, tunnel, forward),
        "direct CONNECT also rejects malformed header names");

    for (const std::string &authority : BLOCKED_TARGETS) {
        const std::string request = std::string("CONNECT ") + authority +
            " HTTP/1.1\r\nHost: " + authority + "\r\n\r\n";
        Require(!muse::testing::DirectRequestForTest(request, host, port, tunnel, forward),
            "direct request rejects non-public or obfuscated destination");
    }
    for (const std::string &authority : PUBLIC_TARGETS) {
        const std::string request = std::string("CONNECT ") + authority +
            " HTTP/1.1\r\nHost: " + authority + "\r\n\r\n";
        Require(muse::testing::DirectRequestForTest(request, host, port, tunnel, forward),
            "direct request allows public destination");
    }
}

void TestDestinationPolicy(int gate, FixtureServer &echo, FixtureServer &proxy)
{
    for (int proxyPort : {0, proxy.port}) {
        muse::BlockWebEgressGate();
        Require(muse::OpenWebEgressGate(proxyPort, 1), "open destination-policy test route");
        const int originBefore = echo.accepted;
        const int proxyBefore = proxy.accepted;
        for (const std::string &authority : BLOCKED_TARGETS) {
            const std::vector<std::string> requests = {
                "CONNECT " + authority + ":443 HTTP/1.1\r\n\r\n",
                "GET http://" + authority + "/ HTTP/1.1\r\n\r\n",
                "OPTIONS * HTTP/1.1\r\nHost: " + authority + "\r\n\r\n",
                "GET http://example.com/ HTTP/1.1\r\nHost: " + authority + "\r\n\r\n"
            };
            for (const std::string &request : requests) {
                const int client = Dial(gate);
                Require(client >= 0 && Send(client, request) &&
                    ReadUntil(client, "\r\n\r\n") == "HTTP/1.1 403 Forbidden\r\n"
                        "Connection: close\r\nContent-Length: 0\r\n\r\n",
                    "non-public target returns 403 before direct or proxy dial");
                close(client);
            }
        }
        for (const char *authority : {"[::1", "[8.8.8.8]", "[chatgpt.com]", "example.com:",
            "example.com:0", "example.com:65536", "[fe80::1%eth0]", "[fe80::1%25eth0]",
            "foo..example.com", "example.com..", "-bad.example", "user@example.com", "::1", "[gg::1]"}) {
            const int client = Dial(gate);
            Require(client >= 0 && Send(client, std::string("CONNECT ") + authority +
                " HTTP/1.1\r\n\r\n") && Read(client).find("200") == std::string::npos,
                "malformed or zone-id authority fails closed");
            close(client);
        }
        Require(echo.accepted == originBefore && proxy.accepted == proxyBefore,
            "rejected targets never reach origin or Mihomo upstream");
        if (proxyPort > 0) {
            for (const std::string &authority : PUBLIC_TARGETS) {
                const int client = Tunnel(gate, authority + ":443");
                Require(client >= 0, "public target still reaches verified proxy");
                close(client);
                const int httpClient = Dial(gate);
                Require(httpClient >= 0 && Send(httpClient, "GET http://" + authority +
                    "/ HTTP/1.1\r\nHost: " + authority + "\r\nConnection: keep-alive\r\n\r\n") &&
                    ReadUntil(httpClient, "\r\n\r\n").find("200") != std::string::npos &&
                    !proxy.invalidHttpPersistence,
                    "public HTTP proxy request closes before any unchecked keep-alive target");
                close(httpClient);
            }
        }
    }
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after destination-policy tests");
}

void TestDirectNetworkCheckThrottle()
{
    const unsigned before = muse::testing::DefaultNetworkChecksForTest();
    Require(muse::testing::AllowOutboundForTest(true), "explicit default-network refresh approves direct route");
    const unsigned checked = muse::testing::DefaultNetworkChecksForTest();
    Require(checked == before + 1, "forced direct check queries default network once");
    Require(muse::testing::AllowOutboundForTest(false) &&
        muse::testing::DefaultNetworkChecksForTest() == checked,
        "tight relay chunks reuse the recent default-network sample");
    muse::testing::SetDefaultNetworkForTest(2);
    Require(!muse::testing::AllowOutboundForTest(true) &&
        muse::testing::DirectNetworkIdForTest() == 0,
        "poll-wake refresh immediately cuts a direct route after default-network flip");
    muse::testing::SetDefaultNetworkForTest(1);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after throttled network check");
}

void CheckOneShotHandoff(int gate, int waiting)
{
    const int budget = muse::testing::HandoffWaitMsForTest();
    pollfd held{waiting, POLLIN, 0};
    Require(poll(&held, 1, budget / 3) == 0, "handoff holds traffic before duplicate callback");
    muse::BlockWebEgressGate(true);
    Require(poll(&held, 1, budget / 2) == 0, "duplicate callback keeps the original pause active");
    muse::BlockWebEgressGate(true);
    Require(poll(&held, 1, budget / 3) > 0, "duplicates cannot extend the original handoff deadline");
    char byte = 0;
    const ssize_t received = recv(waiting, &byte, sizeof(byte), 0);
    Require(received == 0 || (received < 0 && errno == ECONNRESET),
        "expired handoff closes the old socket without forwarding queued bytes");
    close(waiting);
    muse::BlockWebEgressGate(true);
    const int late = Dial(gate);
    pollfd rejected{late, POLLIN, 0};
    Require(late >= 0 && poll(&rejected, 1, 500) > 0 && recv(late, &byte, sizeof(byte), 0) == 0,
        "late callback cannot arm another waiting window before a verified open");
    close(late);
}

void TestNoProxyHandoffDeadline(int gate)
{
    muse::BlockWebEgressGate(true);
    const int waiting = Dial(gate);
    Require(waiting >= 0, "client can wait during a no-proxy handoff");
    CheckOneShotHandoff(gate, waiting);
    Require(muse::OpenWebEgressGate(0, 1), "new direct route opens after no-proxy timeout");
}

int ListenLoopback(sockaddr *address, socklen_t size)
{
    const int listener = socket(address->sa_family, SOCK_STREAM, 0);
    Require(listener >= 0 && bind(listener, address, size) == 0 && listen(listener, 4) == 0 &&
        getsockname(listener, address, &size) == 0, "numeric loopback listener");
    return listener;
}

void TestNumericAddresses(int gate, int echoPort, int proxyPort)
{
    sockaddr_in alternative{};
    alternative.sin_family = AF_INET;
    alternative.sin_addr.s_addr = htonl(INADDR_LOOPBACK + 1);
    const int ipv4 = ListenLoopback(reinterpret_cast<sockaddr *>(&alternative), sizeof(alternative));
    Require(muse::testing::ConnectForTest("127.0.0.2", ntohs(alternative.sin_port)),
        "numeric IPv4 fast path is independent of the proxy address");
    close(ipv4);

    sockaddr_in6 address{};
    address.sin6_family = AF_INET6;
    address.sin6_addr = in6addr_loopback;
    const int listener = ListenLoopback(reinterpret_cast<sockaddr *>(&address), sizeof(address));
    const int port = ntohs(address.sin6_port);
    Require(muse::testing::ConnectForTest("127.0.0.1", echoPort) &&
        muse::testing::ConnectForTest("::1", port) && muse::testing::ConnectForTest("[::1]", port),
        "numeric IPv4, bare IPv6 and bracketed IPv6 connect directly");
    muse::testing::SetAllowPrivateDestinationsForTest(false);
    Require(!muse::testing::ConnectForTest("127.0.0.1", echoPort) &&
        !muse::testing::ConnectForTest("::1", port) &&
        !muse::testing::ConnectForTest("[::1]", port),
        "numeric private fast paths reject non-public destinations by default");
    muse::testing::SetAllowPrivateDestinationsForTest(true);
    const int direct = Tunnel(gate, "[::1]:" + std::to_string(port));
    Require(direct < 0, "IPv6 loopback client target is rejected");
    close(listener);

    Require(muse::OpenWebEgressGate(proxyPort, 0), "open loopback proxy for numeric upstream");
#ifdef MUSE_WEB_EGRESS_TEST_DNS
    const int beforeProxyDials = socketsCreated;
    Require(!muse::testing::ConnectForTest("echo.test", echoPort) &&
        !muse::testing::ConnectForTest("127.0.0.1", echoPort) && lookups == 0 && socketsCreated == beforeProxyDials,
        "proxy-only mode refuses an origin hostname and wrong loopback port before DNS or socket creation");
#endif
    const int proxied = Tunnel(gate, "origin.invalid:443");
    Require(proxied >= 0 && Send(proxied, "proxy") && Read(proxied) == "proxy",
        "loopback proxy relays without resolving the origin");
    close(proxied);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after numeric upstream");
#ifdef MUSE_WEB_EGRESS_TEST_DNS
    Require(lookups == 0 && freedResults == 0, "numeric targets and proxy upstream bypass getaddrinfo");
    const int before = socketsCreated;
    Require(muse::testing::ConnectForTest("echo.test", echoPort) && lookups == 1 && freedResults == 1 &&
        socketsCreated == before + 1,
        "hostname lookup still connects and releases its result");
    Require(!muse::testing::ConnectForTest("stale.test", echoPort) && lookups == 2 && freedResults == 2 &&
        socketsCreated == before + 1,
        "route cut during DNS frees the stale result without opening a socket");
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after stale DNS result");
    muse::testing::SetDefaultNetworkForTest(0);
    Require(!muse::testing::ConnectForTest("echo.test", echoPort) && lookups == 2,
        "unknown default blocked before DNS");
    muse::testing::SetDefaultNetworkForTest(1);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct before DNS race");
    Require(!muse::testing::ConnectForTest("move.test", echoPort) && lookups == 3 && freedResults == 3,
        "changed default during DNS prevents connect and frees the result");
    muse::testing::SetDefaultNetworkForTest(1);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after DNS race");
    muse::testing::SetAllowPrivateDestinationsForTest(false);
    const std::vector<std::string> directDnsAllowed = {
        "198.18.0.8", "198.20.0.1", "100.64.0.1", "10.0.0.1", "172.16.0.1",
        "192.168.1.1", "240.0.0.1", "fc00::1"
    };
    for (size_t i = 0; i < directDnsAllowed.size(); ++i) {
        const int beforeDial = socketsCreated;
        (void)muse::testing::ConnectForTest("plan1-allow-" + std::to_string(i), echoPort);
        Require(socketsCreated > beforeDial, "Plan 1 direct DNS allows dialing each allowed matrix entry");
    }
    const std::vector<std::string> directDnsBlocked = {
        "0.0.0.0", "127.0.0.1", "127.0.0.2", "169.254.169.254", "224.0.0.1",
        "::", "::1", "fe80::1", "ff02::1",
        "::ffff:127.0.0.1", "::ffff:169.254.169.254", "::ffff:0.0.0.1",
        "::7f00:1", "::ffff:0:7f00:1", "64:ff9b::7f00:1", "2002:7f00:1::",
        "2001:0::80ff:fffe"
    };
    for (size_t i = 0; i < directDnsBlocked.size(); ++i) {
        const int beforeDial = socketsCreated;
        Require(!muse::testing::ConnectForTest("plan1-block-" + std::to_string(i), echoPort) &&
            socketsCreated == beforeDial, "Plan 1 direct DNS blocks each floor matrix entry before dialing");
    }
    const int socketsBeforeFloorDns = socketsCreated;
    Require(!muse::testing::ConnectForTest("evil-floor.test", echoPort) &&
        socketsCreated == socketsBeforeFloorDns, "DNS-resolved loopback-only results are blocked before dialing");
    const int socketsBeforeMixedDns = socketsCreated;
    (void)muse::testing::ConnectForTest("evil.test", echoPort);
    Require(socketsCreated == socketsBeforeMixedDns + 1,
        "Plan 1 mixed DNS filters loopback and ::1 while permitting 10.0.0.1 dial attempt");
    for (const char *target : {"127.0.0.1", "198.18.0.1", "10.0.0.1", "[::1]", "169.254.169.254"}) {
        const int beforeLiteral = socketsCreated;
        Require(!muse::testing::ConnectForTest(target, echoPort) && socketsCreated == beforeLiteral,
            "direct literal client destination blocked before dialing");
    }
    muse::testing::SetAllowPrivateDestinationsForTest(true);
#endif
}
}

int main()
{
    // Existing integration fixtures intentionally terminate on loopback. The
    // production default remains fail-closed; the seam is enabled only for
    // those fixtures and disabled around the rejection regressions above.
    muse::testing::SetAllowPrivateDestinationsForTest(true);
    const int optionProbe = socket(AF_INET, SOCK_STREAM, 0);
    Require(optionProbe >= 0 && muse::testing::ConfigureGateSocketForTest(optionProbe),
        "shared gate socket configuration succeeds");
    int noDelay = 0;
    socklen_t noDelaySize = sizeof(noDelay);
    const int statusFlags = fcntl(optionProbe, F_GETFL, 0);
    const int descriptorFlags = fcntl(optionProbe, F_GETFD, 0);
    Require(getsockopt(optionProbe, IPPROTO_TCP, TCP_NODELAY, &noDelay, &noDelaySize) == 0 &&
        noDelay == 1 && (statusFlags & O_NONBLOCK) != 0 &&
        (descriptorFlags & FD_CLOEXEC) != 0,
        "gate sockets enable TCP_NODELAY and nonblocking close-on-exec");
    close(optionProbe);

#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
    failCreateAt = 1;
    Require(muse::EnsureWebEgressGate() == 0, "watchdog startup failure leaves no listener");
    failCreateAt = 2;
    Require(muse::EnsureWebEgressGate() == 0, "accept startup failure releases the unowned listener");
    for (int fault : {POLLERR, POLLNVAL}) {
        pollFailure = fault;
        Require(muse::EnsureWebEgressGate() > 0, "listener can restart after startup failure");
        bool stopped = false;
        for (int i = 0; i < 100 && !stopped; ++i) {
            usleep(10000);
            stopped = !muse::OpenWebEgressGate(0, 1);
        }
        Require(stopped && pollFailure == 0, "fatal poll event retires the listener and blocks the gate");
    }
#endif
    FixtureServer *echo = new FixtureServer(false);
    FixtureServer *proxy = new FixtureServer(true);
    const int gate = muse::EnsureWebEgressGate();
    Require(gate > 0, "gate starts on loopback");
    const std::string authority = "gate-echo.test:" + std::to_string(echo->port);
    Require(Tunnel(gate, authority) < 0 && echo->accepted == 0, "starts blocked");
    Require(!muse::OpenWebEgressGate(0, 0), "unknown direct network fails closed");
    Require(muse::OpenWebEgressGate(0, 1), "open intentional direct");
    TestNumericAddresses(gate, echo->port, proxy->port);
    // Simulate an OS route change before delivery of any ArkTS callback.
    const int direct = Tunnel(gate, authority);
    Require(direct >= 0 && Send(direct, "before") && Read(direct) == "before",
        "direct fixture established on the prior network");
    const int acceptedBefore = echo->accepted.load();
    const size_t bytesBefore = echo->payloadBytes.load();
    muse::testing::SetDefaultNetworkForTest(2);
    Send(direct, "forbidden");
    Require(Read(direct).empty(), "changed default closes an existing direct uplink");
    close(direct);
    Require(echo->payloadBytes.load() == bytesBefore, "no outbound payload reaches the stale upstream");
    Require(Tunnel(gate, authority) < 0 && echo->accepted.load() == acceptedBefore,
        "stale direct epoch cannot dial a literal");
    Require(muse::OpenWebEgressGate(0, 1), "inject delayed approval for the obsolete direct route");
    Require(Tunnel(gate, authority) < 0 && echo->accepted.load() == acceptedBefore,
        "delayed ArkTS approval cannot bypass the native network check");
    muse::testing::SetDefaultNetworkForTest(0);
    Require(muse::OpenWebEgressGate(0, 1) && Tunnel(gate, authority) < 0 &&
        echo->accepted.load() == acceptedBefore, "unknown default rejects direct dials");
    Require(muse::OpenWebEgressGate(proxy->port, 0), "verified proxy remains local during native network checks");
    const int verifiedProxy = Tunnel(gate, authority);
    Require(verifiedProxy >= 0 && Send(verifiedProxy, "proxy") && Read(verifiedProxy) == "proxy" &&
        echo->accepted.load() == acceptedBefore, "native network rejection cannot fall back from proxy to direct");
    close(verifiedProxy);
    muse::testing::SetDefaultNetworkForTest(1);
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after native network checks");
    Require(muse::testing::DirectNetworkIdForTest() == 1,
        "open direct route records its approved network id");
    echo->holdResponses = true;
    echo->releaseResponses = false;
    const size_t inboundBytesBefore = echo->payloadBytes.load();
    const int inbound = Tunnel(gate, authority);
    Require(inbound >= 0 && Send(inbound, "inbound-only"),
        "direct stream has an in-flight response for network change");
    for (int i = 0; i < 200 && echo->payloadBytes.load() == inboundBytesBefore; ++i) { usleep(1000); }
    Require(echo->payloadBytes.load() > inboundBytesBefore, "origin received data before holding its reply");
    muse::testing::SetDefaultNetworkForTest(2);
    echo->releaseResponses = true;
    pollfd inboundPoll{inbound, POLLIN, 0};
    Require(poll(&inboundPoll, 1, 1500) > 0 && Read(inbound).empty(),
        "default network change blocks an existing direct inbound relay");
    close(inbound);
    echo->holdResponses = false;
    muse::testing::SetDefaultNetworkForTest(1);
    Require(muse::testing::DirectNetworkIdForTest() == 0,
        "network change block clears the stale direct network id");
    Require(muse::OpenWebEgressGate(0, 1), "restore direct route after inbound network gate");
    TestDirectNetworkCheckThrottle();
    Require(muse::testing::RelayThreadStackBytesForTest() == 256 * 1024,
        "relay workers use 256 KiB stacks after minimum/page alignment");
    TestWaitDeadline();
    TestDirectRequestPolicy();
    TestDestinationPolicy(gate, *echo, *proxy);
#ifdef MUSE_WEB_EGRESS_TEST_DNS
    CheckDialRace(gate, *echo);
#endif
#ifdef MUSE_WEB_EGRESS_TEST_FAULTS
    const auto start = std::chrono::steady_clock::now();
    exhaustDescriptors = true;
    const int recoveredClient = Tunnel(gate, authority);
    Require(recoveredClient >= 0 && !exhaustDescriptors &&
        std::chrono::steady_clock::now() - start >= std::chrono::milliseconds(90),
        "EMFILE backs off and then accepts the queued client");
    close(recoveredClient);
#endif
    int client = Dial(gate);
    const std::string websocketRequest = "GET http://gate-echo.test:" + std::to_string(echo->port) +
        "/ws HTTP/1.1\r\nHost: gate-echo.test\r\nConnection: keep-alive,\tUpGrAdE \r\n"
        "Upgrade: WebSocket\r\nSec-WebSocket-Version: 13\r\nProxy-Authorization: discarded\r\n\r\n";
    Require(client >= 0 && Send(client, websocketRequest), "send direct-mode WebSocket upgrade request");
    const std::string websocketForwarded = ReadUntil(client, "\r\n\r\n");
    Require(websocketForwarded.find("GET /ws HTTP/1.1\r\n") != std::string::npos &&
        websocketForwarded.find("Connection: Upgrade\r\n") != std::string::npos &&
        websocketForwarded.find("Upgrade: websocket\r\n") != std::string::npos &&
        websocketForwarded.find("Sec-WebSocket-Version: 13\r\n") != std::string::npos &&
        websocketForwarded.find("Connection: close") == std::string::npos &&
        websocketForwarded.find("Proxy-Authorization:") == std::string::npos,
        "direct HTTP preserves WebSocket upgrade headers and filters proxy credentials");
    close(client);
    client = Dial(gate);
    Require(client >= 0 && Send(client, "GET http://" + authority + "/plain HTTP/1.1\r\n"
        "Connection: no-upgrade\r\nUpgrade: websocket\r\nProxy-Connection: keep-alive\r\n\r\n") &&
        ReadUntil(client, "\r\n\r\n") == "GET /plain HTTP/1.1\r\nConnection: close\r\n\r\n",
        "ordinary HTTP cannot upgrade on a partial token or reuse a direct connection");
    close(client);

    FixtureServer *halfClose = new FixtureServer(false, false, true);
    client = Tunnel(gate, "gate-echo.test:" + std::to_string(halfClose->port));
    const std::string halfCloseBody = "request-body-before-half-close";
    Require(client >= 0 && SendAll(client, halfCloseBody.data(), halfCloseBody.size()) &&
        shutdown(client, SHUT_WR) == 0, "client half-closes request after sending its body");
    std::string drainedReply(HALF_CLOSE_REPLY.size(), '\0');
    Require(ReceiveExact(client, drainedReply.data(), drainedReply.size()) && drainedReply == HALF_CLOSE_REPLY,
        "relay drains the complete response after forwarding SHUT_WR");
    char halfCloseEof = 0;
    Require(recv(client, &halfCloseEof, sizeof(halfCloseEof), 0) == 0,
        "half-close response ends with a clean EOF");
    close(client);

    int constrained[2] = {-1, -1};
    Require(socketpair(AF_UNIX, SOCK_STREAM, 0, constrained) == 0,
        "create constrained send-loop test sockets");
    const int smallSendBuffer = 4096;
    const int senderFlags = fcntl(constrained[0], F_GETFL, 0);
    Require(setsockopt(constrained[0], SOL_SOCKET, SO_SNDBUF, &smallSendBuffer,
        sizeof(smallSendBuffer)) == 0 && senderFlags >= 0 &&
        fcntl(constrained[0], F_SETFL, senderFlags | O_NONBLOCK) == 0,
        "constrain nonblocking sender buffer");
    std::string pressuredPayload(2 * 1024 * 1024, 'p');
    std::string pressuredReceived(pressuredPayload.size(), '\0');
    std::thread pressuredReader([&] {
        size_t received = 0;
        while (received < pressuredReceived.size()) {
            const size_t chunk = std::min<size_t>(16384, pressuredReceived.size() - received);
            if (!ReceiveExact(constrained[1], pressuredReceived.data() + received, chunk)) {
                return;
            }
            received += chunk;
            usleep(500);
        }
    });
    const bool pressuredSent = muse::testing::SendAllForTest(constrained[0],
        pressuredPayload.data(), pressuredPayload.size());
    pressuredReader.join();
    close(constrained[0]);
    close(constrained[1]);
    Require(pressuredSent && pressuredReceived == pressuredPayload,
        "production send loop completes a large write through constrained socket backpressure");
    client = Tunnel(gate, authority);
    Require(client >= 0 && Send(client, "direct") && Read(client) == "direct", "direct CONNECT relay");
    close(client);
    client = Tunnel(gate, authority);
    std::string payload(4 * 1024 * 1024, 'x');
    std::string received(payload.size(), '\0');
    std::atomic<bool> payloadSent{false};
    std::thread sender([&] {
        payloadSent = SendAll(client, payload.data(), payload.size());
    });
    const bool payloadReceived = ReceiveExact(client, received.data(), received.size());
    if (!payloadReceived) {
        shutdown(client, SHUT_RDWR);
    }
    sender.join();
    Require(payloadReceived && payloadSent.load() && received == payload,
        "large stream survives partial socket writes without truncation");
    close(client);
    client = Tunnel(gate, authority);
    Require(client >= 0, "reopen direct tunnel for handoff verification");
    muse::BlockWebEgressGate(true);
    Require(Read(client).empty(), "handoff cuts the previously established stream");
    close(client);
    const int waiting = Dial(gate);
    const std::string handshake = "CONNECT " + authority + " HTTP/1.1\r\n\r\n";
    const int oldOriginCount = echo->accepted;
    Require(waiting >= 0 && Send(waiting, handshake), "new request admitted locally");
    pollfd held{waiting, POLLIN, 0};
    Require(poll(&held, 1, 100) == 0 && echo->accepted == oldOriginCount,
        "pending handoff neither fails the browser request nor dials an origin");
    const int oldProxyCount = proxy->accepted;
    Require(muse::OpenWebEgressGate(proxy->port, 0), "release held request on verified proxy");
    Require(Read(waiting).find("200 Connection Established") != std::string::npos &&
        proxy->accepted == oldProxyCount + 1 && echo->accepted == oldOriginCount,
        "held CONNECT uses only the replacement route");
    muse::BlockWebEgressGate(true);
    Require(Send(waiting, "hold"), "queue data on a protected tunnel");
    Require(poll(&held, 1, 100) == 0, "no forwarding while revalidation is pending");
    muse::BlockWebEgressGate(true);
    Require(muse::OpenWebEgressGate(proxy->port, 0) && Read(waiting) == "hold" &&
        proxy->accepted == oldProxyCount + 1, "same approved proxy resumes original tunnel");
    const size_t bytesBeforePause = proxy->payloadBytes.load();
    muse::BlockWebEgressGate(true);
    Require(Send(waiting, "hold-through-repeated-pause"), "queue bytes before repeated pause");
    CheckOneShotHandoff(gate, waiting);
    Require(proxy->payloadBytes == bytesBeforePause && proxy->accepted == oldProxyCount + 1 &&
        echo->accepted == oldOriginCount, "expired pause neither forwards nor redials either destination");
    Require(muse::OpenWebEgressGate(proxy->port, 0), "reopen verified proxy after timeout");
    const int replacement = Tunnel(gate, authority);
    Require(replacement >= 0 && Send(replacement, "fresh") && Read(replacement) == "fresh" &&
        proxy->accepted == oldProxyCount + 2 && echo->accepted == oldOriginCount,
        "only a fresh CONNECT reaches the reopened proxy");
    int sse = Tunnel(gate, authority);
    int websocket = Tunnel(gate, authority);
    const std::string initialEvent = "data: before-switch\n\n";
    const std::string initialFrame("\x81\x05hello", 7);
    Require(sse >= 0 && websocket >= 0 && Send(sse, initialEvent) && Read(sse) == initialEvent &&
        Send(websocket, initialFrame) && Read(websocket) == initialFrame,
        "establish live SSE and WebSocket-like proxy streams");
    const int proxyAcceptsBeforeLeafSwitch = proxy->accepted;
    muse::BlockWebEgressGate(true);
    const std::string queuedEvent = "data: after-switch\n\n";
    const std::string queuedFrame("\x81\x05world", 7);
    Require(Send(sse, queuedEvent) && Send(websocket, queuedFrame),
        "queue existing SSE and WebSocket traffic during selector proof");
    Require(muse::OpenWebEgressGate(proxy->port, 0), "commit verified leaf on the stable proxy ingress");
    char eventBytes[sizeof("data: after-switch\n\n") - 1];
    char frameBytes[7];
    Require(ReceiveExact(sse, eventBytes, sizeof(eventBytes)) &&
        std::string(eventBytes, sizeof(eventBytes)) == queuedEvent &&
        ReceiveExact(websocket, frameBytes, sizeof(frameBytes)) &&
        std::string(frameBytes, sizeof(frameBytes)) == queuedFrame &&
        proxy->accepted == proxyAcceptsBeforeLeafSwitch,
        "leaf switch preserves SSE and WebSocket streams without redial");
    close(sse);
    close(websocket);
    muse::BlockWebEgressGate(true);
    Require(muse::OpenWebEgressGate(0, 1) && Read(replacement).empty(), "a direct route cannot inherit a proxy stream");
    close(replacement);
    muse::BlockWebEgressGate(true);
    const int canceled = Dial(gate);
    Require(canceled >= 0 && Send(canceled, handshake), "stage request during second handoff");
    muse::BlockWebEgressGate();
    Require(Read(canceled).empty(), "terminal failure cancels held requests");
    close(canceled);
    Require(muse::OpenWebEgressGate(0, 1), "restore direct after failed handoff");
    client = Tunnel(gate, authority);
    Require(muse::OpenWebEgressGate(0, 1) && Send(client, "stable") && Read(client) == "stable",
        "same-route publications preserve stream");
    muse::BlockWebEgressGate();
    Require(Read(client).empty(), "barrier shuts down active client");
    close(client);
    const int before = echo->accepted;
    Require(Tunnel(gate, authority) < 0 && echo->accepted == before, "blocked route never dials origin");
    Require(muse::OpenWebEgressGate(0, 1), "restore direct for stale handshake");
    client = Dial(gate);
    Require(client >= 0 && Send(client, "CON"), "partial request admitted");
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(proxy->port, 1), "open new verified upstream");
    Send(client, "NECT " + authority + " HTTP/1.1\r\n\r\n");
    Require(Read(client).empty(), "old partial request cannot cross route epoch");
    close(client);
    client = Tunnel(gate, "must-not-resolve.invalid:443");
    Require(client >= 0 && Send(client, "upstream") && Read(client) == "upstream",
        "proxy mode forwards CONNECT without origin DNS");
    muse::BlockWebEgressGate();
    Require(Read(client).empty(), "barrier shuts down proxy tunnel");
    close(client);
    Require(!muse::OpenWebEgressGate(gate, 1) && Tunnel(gate, authority) < 0,
        "self-routing fails closed");
    Require(!muse::OpenWebEgressGate(-1, 1) && !muse::OpenWebEgressGate(65536, 1),
        "invalid upstream fails closed");
    Require(muse::OpenWebEgressGate(0, 1), "restore direct");
    Require(Tunnel(gate, "127.0.0.1:bad") < 0 && Tunnel(gate, "user@127.0.0.1:443") < 0,
        "malformed authority rejected");

    FixtureServer *resetProxy = new FixtureServer(true, true);
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(resetProxy->port, 0), "open reset-test proxy");
    const int resetClient = Tunnel(gate, "reset-target.invalid:443");
    Require(resetClient >= 0, "reset-test proxy establishes a tunnel before closing");
    std::string resetPayload(8 * 1024 * 1024, 'r');
    std::thread resetSender([&] { SendAll(resetClient, resetPayload.data(), resetPayload.size()); });
    usleep(100000);
    resetProxy->releaseReset = true;
    resetSender.join();
    pollfd resetPoll{resetClient, POLLIN, 0};
    const int resetResult = poll(&resetPoll, 1, 5000);
    char resetByte = 0;
    const ssize_t resetRead = resetResult > 0 ? recv(resetClient, &resetByte, sizeof(resetByte), 0) : -1;
    Require(resetProxy->resetIssued.load() && resetResult > 0 && resetRead == 0,
        "upstream peer reset is observed as a closed relay client socket");
    close(resetClient);
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(0, 1), "restore direct route after upstream reset");
    client = Tunnel(gate, authority);
    Require(client >= 0 && Send(client, "alive") && Read(client) == "alive",
        "upstream reset does not SIGPIPE the native process");
    close(client);

    // Bounded-stack relay workers: all 64 concurrent tunnels must run
    // independently, the cap must reject overflow, and capacity must recover.
    muse::BlockWebEgressGate();
    Require(muse::OpenWebEgressGate(0, 1), "restore direct for concurrency");
    usleep(100000);
    std::vector<int> clients;
    clients.reserve(64);
    for (int i = 0; i < 64; i++) {
        const int tunnel = Tunnel(gate, authority);
        if (tunnel < 0) {
            break;
        }
        clients.push_back(tunnel);
    }
    Require(clients.size() == 64, "64 concurrent relay threads admitted");
    bool independent = true;
    for (size_t i = 0; i < clients.size(); i++) {
        const std::string payload = "tunnel-" + std::to_string(i);
        if (!Send(clients[i], payload) || Read(clients[i]) != payload) {
            independent = false;
            break;
        }
    }
    Require(independent, "64 concurrent tunnels relay independently");
    const unsigned limitTracesBefore = muse::testing::ClientLimitTracesForTest();
    const int overflow = Dial(gate);
    if (overflow >= 0) {
        Send(overflow, handshake);
        Require(Read(overflow).empty(), "client cap rejects overflow tunnel");
        close(overflow);
    } else {
        Require(false, "client cap rejects overflow tunnel");
    }
    Require(muse::testing::ClientLimitTracesForTest() == limitTracesBefore + 1,
        "64-client limit emits one numeric-only trace");
    for (int fd : clients) {
        close(fd);
    }
    bool recovered = false;
    for (int attempt = 0; attempt < 40 && !recovered; attempt++) {
        usleep(25000);
        const int probe = Tunnel(gate, authority);
        if (probe >= 0) {
            recovered = true;
            close(probe);
        }
    }
    Require(recovered, "relay capacity recovers after concurrent tunnels close");
    TestNoProxyHandoffDeadline(gate);

#ifdef MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS
    Require(muse::OpenWebEgressGate(0, 1), "restore direct for idle timeout check");
    const int idle = Tunnel(gate, authority);
    Require(idle >= 0, "idle timeout test tunnel opens");
    pollfd idlePoll{idle, POLLIN, 0};
    const int idleResult = poll(&idlePoll, 1, MUSE_WEB_EGRESS_IDLE_TIMEOUT_MS + 3000);
    char eofByte = 0;
    Require(idleResult > 0 && recv(idle, &eofByte, sizeof(eofByte), 0) == 0,
        "inactive relay tunnel closes at its configured idle deadline");
    close(idle);
#endif

    std::cout << "Native loopback gate tests passed." << std::endl;
    return 0;
}
#endif
