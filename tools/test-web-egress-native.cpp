// Loopback-only integration tests. No account, internet or proxy credentials.
#include "web_egress_gate.h"
#include "web_egress_gate_test.h"
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <atomic>
#include <algorithm>
#include <cerrno>
#include <cstdlib>
#include <iostream>
#include <string>
#include <thread>
#include <vector>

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

struct FixtureServer {
    int port = 0;
    std::atomic<int> accepted{0};
    std::atomic<bool> releaseReset{false};
    std::atomic<bool> resetIssued{false};
    // Lives until test process exits, like the production gate owner.
    explicit FixtureServer(bool proxy, bool resetAfterHandshake = false)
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
        std::thread([this, listener, proxy, resetAfterHandshake]() {
            while (true) {
                const int client = accept(listener, nullptr, nullptr);
                if (client < 0) {
                    continue;
                }
                accepted++;
                std::thread([this, client, proxy, resetAfterHandshake]() {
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
                        if (part.empty() || !Send(client, part)) {
                            break;
                        }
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
}

int main()
{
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

    FixtureServer *echo = new FixtureServer(false);
    FixtureServer *proxy = new FixtureServer(true);
    const int gate = muse::EnsureWebEgressGate();
    Require(gate > 0, "gate starts on loopback");
    const std::string authority = "127.0.0.1:" + std::to_string(echo->port);
    Require(Tunnel(gate, authority) < 0 && echo->accepted == 0, "starts blocked");
    Require(!muse::OpenWebEgressGate(0, 0), "unknown direct network fails closed");
    Require(muse::OpenWebEgressGate(0, 1), "open intentional direct");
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
    int client = Tunnel(gate, authority);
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
    Require(muse::OpenWebEgressGate(proxy->port, 0) && Read(waiting) == "hold" &&
        proxy->accepted == oldProxyCount + 1, "same approved proxy resumes original tunnel");
    muse::BlockWebEgressGate(true);
    Require(muse::OpenWebEgressGate(0, 1) && Read(waiting).empty(), "a direct route cannot inherit a proxy stream");
    close(waiting);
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
    const int overflow = Dial(gate);
    if (overflow >= 0) {
        Send(overflow, handshake);
        Require(Read(overflow).empty(), "client cap rejects overflow tunnel");
        close(overflow);
    } else {
        Require(false, "client cap rejects overflow tunnel");
    }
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
