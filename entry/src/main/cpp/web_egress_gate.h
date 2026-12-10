#ifndef MUSE_WEB_EGRESS_GATE_H
#define MUSE_WEB_EGRESS_GATE_H

namespace muse {
// One process-wide loopback HTTP ingress, initially blocked.
int EnsureWebEgressGate();
// Synchronously invalidates and shuts down every accepted/forwarded socket.
// During a handoff, new connections may wait locally for a verified route.
void BlockWebEgressGate(bool handoff = false);
// 0 = intentional direct; 1..65535 = the verified loopback proxy.
// Reapplying the same route keeps existing streams alive.
bool OpenWebEgressGate(int upstreamPort, int directNetworkId);
}

#endif
