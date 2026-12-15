#ifndef MUSE_WEB_EGRESS_GATE_TEST_H
#define MUSE_WEB_EGRESS_GATE_TEST_H

#include <cstddef>

namespace muse {
namespace testing {
void SetDefaultNetworkForTest(int network);
// Native integration-test seam for the socket configuration shared by every
// accepted client and dialed upstream socket.
bool ConfigureGateSocketForTest(int fd);
// Exercise the production send loop against constrained test sockets.
bool SendAllForTest(int fd, const char *bytes, size_t length);
}
}

#endif
