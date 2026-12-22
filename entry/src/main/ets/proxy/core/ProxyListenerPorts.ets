import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { IPreferencesStore } from '../../contracts/CoreContracts';
import { DEFAULT_CONTROLLER_PORT, DEFAULT_MIXED_PORT } from './ProxyConstants';
import { KEY_CONTROLLER_PORT, KEY_MIXED_PORT } from './ProxySettings';

export const LISTENER_SETTINGS: string = 'proxy.local_listeners.v1';
export const LISTENER_STATUS: string = 'proxy.local_listeners.status';
const ATTEMPTS: number = 6;

export interface ListenerPair {
  mixedPort: number;
  controllerPort: number;
}

interface SavedPorts {
  confirmed: ListenerPair;
  requested?: ListenerPair;
}

export interface ListenerView {
  selected: ListenerPair;
  pending?: ListenerPair;
  verified: boolean;
  changed: boolean;
  problem: string;
}

export function defaultListeners(): ListenerPair {
  return { mixedPort: DEFAULT_MIXED_PORT, controllerPort: DEFAULT_CONTROLLER_PORT };
}

export function isListenerPort(n: number): boolean {
  return Number.isInteger(n) && n >= 1 && n <= 65535;
}

export function validListeners(pair: ListenerPair): boolean {
  return !!pair && isListenerPort(pair.mixedPort) && isListenerPort(pair.controllerPort) &&
    pair.mixedPort !== pair.controllerPort;
}

function same(a: ListenerPair, b: ListenerPair): boolean {
  return a.mixedPort === b.mixedPort && a.controllerPort === b.controllerPort;
}

function readPorts(prefs: IPreferencesStore): SavedPorts {
  const raw: string = prefs.getString(LISTENER_SETTINGS, '');
  if (raw.length > 0) {
    try {
      const saved: SavedPorts = JSON.parse(raw) as SavedPorts;
      if (validListeners(saved.confirmed) &&
        (saved.requested === undefined || validListeners(saved.requested))) { return saved; }
    } catch (err) {
      // Fall back to the legacy port keys. A backup may intentionally omit both.
    }
  }
  const legacy: ListenerPair = {
    mixedPort: prefs.getNumber(KEY_MIXED_PORT, DEFAULT_MIXED_PORT),
    controllerPort: prefs.getNumber(KEY_CONTROLLER_PORT, DEFAULT_CONTROLLER_PORT)
  };
  return { confirmed: validListeners(legacy) ? legacy : defaultListeners() };
}

async function persist(prefs: IPreferencesStore, value: SavedPorts): Promise<void> {
  if (!prefs.putStringDurable) { throw new Error('本地存储未就绪'); }
  await prefs.putStringDurable(LISTENER_SETTINGS, JSON.stringify(value));
}

function occupied(err: BusinessError): boolean {
  return err.code === 2301098 || err.code === 2303198;
}

// Only bind IPv4 loopback. Never send a probe, credential or request to an
// unknown listener. A successful bind can silently return a different port.
async function probe(requested: number, avoid: number, mixed: boolean, automatic: boolean): Promise<number> {
  for (let i: number = 0; i < (automatic ? ATTEMPTS : 1); i++) {
    const tcp: socket.TCPSocket = socket.constructTCPSocketInstance();
    let udp: socket.UDPSocket | undefined = undefined;
    try {
      const address: socket.NetAddress = { address: '127.0.0.1', family: 1, port: i === 0 ? requested : 0 };
      await tcp.bind(address);
      const actual: number = (await tcp.getLocalAddress()).port ?? 0;
      if (!isListenerPort(actual)) { throw new Error('未能读取本地端口'); }
      if (actual === avoid || (!automatic && actual !== requested)) { continue; }
      if (mixed) {
        udp = socket.constructUDPSocketInstance();
        await udp.bind({ address: '127.0.0.1', family: 1, port: actual });
        if ((await udp.getLocalAddress()).port !== actual) { continue; }
      }
      return actual;
    } catch (err) {
      if (!occupied(err as BusinessError)) { throw new Error('无法检查本地端口'); }
    } finally {
      if (udp) { try { await udp.close(); } catch (err) { /* bind failed before socket creation */ } }
      try { await tcp.close(); } catch (err) { /* bind failed before socket creation */ }
    }
  }
  throw new Error(mixed ? '代理端口已被占用' : '控制端口已被占用');
}

export async function checkListenerPair(pair: ListenerPair, automatic: boolean,
  owned?: ListenerPair): Promise<ListenerPair> {
  if (!validListeners(pair)) { throw new Error('请输入两个不同的端口号，范围 1–65535'); }
  const mixed: number = owned && owned.mixedPort === pair.mixedPort ? pair.mixedPort :
    await probe(pair.mixedPort, pair.controllerPort, true, automatic);
  const control: number = owned && owned.controllerPort === pair.controllerPort ? pair.controllerPort :
    await probe(pair.controllerPort, mixed, false, automatic);
  return { mixedPort: mixed, controllerPort: control };
}

// The embedded controller and its credentials live for the whole process.
// A remounted coordinator must not mistake its own listeners for a conflict.
export class ListenerSession {
  private initial: Promise<ListenerPair | null> | null = null;
  private selected: ListenerPair | null = null;
  private confirmed: ListenerPair = defaultListeners();
  private staged: ListenerPair | undefined = undefined;
  private verified: boolean = false;
  private changed: boolean = false;
  private problem: string = '';
  private committing: Promise<void> | null = null;
  private consumeOnBoot: boolean = false;
  private staging: boolean = false;

  view(): ListenerView {
    return { selected: this.selected ?? this.confirmed, pending: this.staged,
      verified: this.verified, changed: this.changed, problem: this.problem };
  }

  private publish(): void {
    AppStorage.setOrCreate<string>(LISTENER_STATUS, JSON.stringify(this.view()));
  }

  prepare(prefs: IPreferencesStore): Promise<ListenerPair | null> {
    if (this.selected) { return Promise.resolve(this.selected); }
    if (this.initial) { return this.initial; }
    const attempt: Promise<ListenerPair | null> = this.choose(prefs);
    this.initial = attempt;
    attempt.finally((): void => { if (this.initial === attempt) { this.initial = null; } });
    return attempt;
  }

  private async choose(prefs: IPreferencesStore): Promise<ListenerPair | null> {
    try {
      const saved: SavedPorts = readPorts(prefs);
      this.confirmed = saved.confirmed;
      const requested: ListenerPair = saved.requested ?? saved.confirmed;
      const pair: ListenerPair = await checkListenerPair(requested, true);
      this.consumeOnBoot = saved.requested !== undefined;
      this.selected = pair;
      this.changed = !same(pair, requested);
      this.problem = '';
      this.publish();
      return pair;
    } catch (err) {
      this.problem = '端口检查未完成，代理已阻断，请重试';
      this.publish();
      return null;
    }
  }

  async forConfig(prefs: IPreferencesStore, candidate: boolean): Promise<ListenerPair | null> {
    const pair: ListenerPair | null = await this.prepare(prefs);
    if (!pair || candidate || !this.consumeOnBoot || this.staged) { return pair; }
    // Consume a manual request once at boot, not at app launch. A failed
    // startup or crash keeps the previous confirmed pair on disk.
    try {
      await persist(prefs, { confirmed: this.confirmed });
      this.consumeOnBoot = false;
      return pair;
    } catch (err) {
      this.problem = '未能备份原端口，已停止切换';
      this.publish();
      return null;
    }
  }

  confirm(prefs: IPreferencesStore, ports: ListenerPair): void {
    if (!this.selected || !same(this.selected, ports) || this.verified) { return; }
    this.verified = true;
    this.publish();
    if (same(this.confirmed, this.selected) || this.staged || this.staging) { return; }
    this.committing = this.remember(prefs, this.selected);
  }

  private async remember(prefs: IPreferencesStore, ports: ListenerPair): Promise<void> {
    try {
      await persist(prefs, { confirmed: ports });
      this.confirmed = ports;
      this.problem = '';
    } catch (err) {
      this.problem = '新端口已启用，但未能保存';
    }
    this.publish();
  }

  async stage(prefs: IPreferencesStore, requested: ListenerPair): Promise<void> {
    if (this.staging) { throw new Error('正在保存端口'); }
    this.staging = true;
    try {
      if (this.initial) { await this.initial; }
      if (this.committing) { await this.committing; }
      const checked: ListenerPair = await checkListenerPair(requested, false,
        this.verified && this.selected ? this.selected : undefined);
      if (this.committing) { await this.committing; }
      const cancel: boolean = this.selected !== null && same(checked, this.selected) &&
        same(checked, this.confirmed);
      const next: SavedPorts = { confirmed: this.confirmed, requested: cancel ? undefined : checked };
      await persist(prefs, next);
      this.staged = next.requested;
      this.consumeOnBoot = false;
      this.publish();
    } finally {
      this.staging = false;
    }
  }
}

export const proxyListeners: ListenerSession = new ListenerSession();
