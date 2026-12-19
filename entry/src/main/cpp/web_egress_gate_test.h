#ifndef MUSE_WEB_EGRESS_GATE_TEST_H
#define MUSE_WEB_EGRESS_GATE_TEST_H

#include <cstddef>
#include <string>

namespace muse {
namespace testing {
void SetDefaultNetworkForTest(int network);
// Test-only opt-in for loopback fixture origins. Production builds have no
// equivalent seam and always reject non-public resolved destinations.
void SetAllowPrivateDestinationsForTest(bool allow);
// Native integration-test seam for the socket configuration shared by every
// accepted client and dialed upstream socket.
bool ConfigureGateSocketForTest(int fd);
// Exercise the production send loop against constrained test sockets.
bool SendAllForTest(int fd, const char *bytes, size_t length);
bool DirectRequestForTest(const std::string &request, std::string &host, int &port,
    bool &tunnel, std::string &forward);
int DirectNetworkIdForTest();
unsigned ClientLimitTracesForTest();
unsigned DefaultNetworkChecksForTest();
bool AllowOutboundForTest(bool refreshNetwork);
size_t RelayThreadStackBytesForTest();
int HandoffWaitMsForTest();
}
}

#endif
