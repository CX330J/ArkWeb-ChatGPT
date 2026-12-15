import { describe, expect, it } from '@ohos/hypium';
import { socket } from '@kit.NetworkKit';
import { IPreferencesStore } from '../../../main/ets/contracts/CoreContracts';
import {
  checkListenerPair, defaultListeners, ListenerPair, ListenerSession, validListeners
} from '../../../main/ets/proxy/core/ProxyListenerPorts';

// Never open application preferences or talk to another listener. The only
// traffic involved in these checks is binding and releasing IPv4 loopback.
class SandboxPorts implements IPreferencesStore {
  private record: string = '';
  writes: number = 0;
  constructor(pair: ListenerPair) {
    this.record = JSON.stringify({ confirmed: pair });
  }
  async init(_context: Object): Promise<void> {}
  getString(_key: string, _fallback: string): string { return this.record; }
  async putString(_key: string, _value: string): Promise<void> { throw new Error('durable write required'); }
  async putStringDurable(_key: string, value: string): Promise<void> { this.record = value; this.writes++; }
  getNumber(_key: string, fallback: number): number { return fallback; }
  async putNumber(_key: string, _value: number): Promise<void> {}
  getBoolean(_key: string, fallback: boolean): boolean { return fallback; }
  async putBoolean(_key: string, _value: boolean): Promise<void> {}
  async remove(_key: string): Promise<void> {}
}

async function conflict(udp: boolean, control: boolean): Promise<void> {
  const initial: ListenerPair = await checkListenerPair(defaultListeners(), true);
  const requested: number = control ? initial.controllerPort : initial.mixedPort;
  const address: socket.NetAddress = { address: '127.0.0.1', family: 1, port: requested };
  const datagram: socket.UDPSocket | null = udp ? socket.constructUDPSocketInstance() : null;
  const stream: socket.TCPSocketServer | null = udp ? null : socket.constructTCPSocketServerInstance();
  try {
    try {
      if (datagram !== null) { await datagram.bind(address); }
      if (stream !== null) { await stream.listen(address); }
    } catch (_) {
      throw new Error('test loopback bind failed');
    }
    const storage: SandboxPorts = new SandboxPorts(initial);
    const session: ListenerSession = new ListenerSession();
    const selected: ListenerPair | null = await session.prepare(storage);
    expect(selected !== null).assertTrue();
    if (selected === null) { throw new Error('automatic listener selection failed'); }
    expect(validListeners(selected)).assertTrue();
    expect(session.view().changed).assertTrue();
    expect(storage.writes).assertEqual(0);
    expect(control ? selected.mixedPort : selected.controllerPort)
      .assertEqual(control ? initial.mixedPort : initial.controllerPort);
    expect((control ? selected.controllerPort : selected.mixedPort) !== requested).assertTrue();
    const retry: ListenerPair | null = await session.forConfig(storage, true);
    expect(JSON.stringify(retry)).assertEqual(JSON.stringify(selected));
    let rejected: boolean = false;
    try { await checkListenerPair(initial, false); } catch (_) { rejected = true; }
    expect(rejected).assertTrue();
    session.confirm(storage, selected);
    await Promise.resolve();
    expect(storage.writes).assertEqual(1);
    const next: ListenerPair | null = await new ListenerSession().prepare(storage);
    expect(JSON.stringify(next)).assertEqual(JSON.stringify(selected));
  } finally {
    try {
      if (datagram !== null) { await datagram.close(); }
      if (stream !== null) { await stream.close(); }
    } catch (_) {
      throw new Error('test loopback release failed');
    }
  }
  const released: ListenerPair = await checkListenerPair(initial, false);
  expect(JSON.stringify(released)).assertEqual(JSON.stringify(initial));
}

export default function listenerPortsTest(): void {
  describe('ArkWebLocalListeners', () => {
    it('unoccupiedPortsStayFixed', 0, async () => {
      const pair: ListenerPair = await checkListenerPair(defaultListeners(), true);
      const storage: SandboxPorts = new SandboxPorts(pair);
      const session: ListenerSession = new ListenerSession();
      const selected: ListenerPair | null = await session.prepare(storage);
      expect(JSON.stringify(selected)).assertEqual(JSON.stringify(pair));
      expect(session.view().changed).assertFalse();
      session.confirm(storage, pair);
      expect(storage.writes).assertEqual(0);
    });
    it('proxyTcpConflict', 0, async () => { await conflict(false, false); });
    it('proxyUdpConflict', 0, async () => { await conflict(true, false); });
    it('controllerTcpConflict', 0, async () => { await conflict(false, true); });
  });
}
