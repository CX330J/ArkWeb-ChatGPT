// Loopback-only integration tests. No account, internet or proxy credentials.
#include "web_egress_gate.h"
#include <arpa/inet.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <atomic>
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

struct FixtureServer {
    int port = 0;
    std::atomic<int> accepted{0};
    // Lives until test process exits, like the production gate owner.
    explicit FixtureServer(bool proxy)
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
        std::thread([this, listener, proxy]() {
            while (true) {
                const int client = accept(listener, nullptr, nullptr);
                if (client < 0) {
                    continue;
                }
                accepted++;
                std::thread([client, proxy]() {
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
    FixtureServer *echo = new FixtureServer(false);
    FixtureServer *proxy = new FixtureServer(true);
    const int gate = muse::EnsureWebEgressGate();
    Require(gate > 0, "gate starts on loopback");
    const std::string authority = "127.0.0.1:" + std::to_string(echo->port);
    Require(Tunnel(gate, authority) < 0 && echo->accepted == 0, "starts blocked");
    Require(!muse::OpenWebEgressGate(0, 0), "unknown direct network fails closed");
    Require(muse::OpenWebEgressGate(0, 1), "open intentional direct");
    int client = Tunnel(gate, authority);
    Require(client >= 0 && Send(client, "direct") && Read(client) == "direct", "direct CONNECT relay");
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
    std::cout << "Native loopback gate tests passed." << std::endl;
    return 0;
}
