from pathlib import Path
import sys

path = Path(sys.argv[1]) / "listener" / "listener.go"
text = path.read_text(encoding="utf-8")
old = """func Cleanup() {
\tcloseTunListener()
}
"""
new = """func Cleanup() {
\t// Shutdown must release every local ingress listener. The upstream
\t// cleanup only closed TUN, which left mixed/socks/http ports bound after
\t// MihomoStop and made a subsequent start depend on stale sockets.
\tmixedMux.Lock()
\tif mixedListener != nil {
\t\t_ = mixedListener.Close()
\t\tmixedListener = nil
\t}
\tif mixedUDPLister != nil {
\t\t_ = mixedUDPLister.Close()
\t\tmixedUDPLister = nil
\t}
\tmixedMux.Unlock()

\tsocksMux.Lock()
\tif socksListener != nil {
\t\t_ = socksListener.Close()
\t\tsocksListener = nil
\t}
\tif socksUDPListener != nil {
\t\t_ = socksUDPListener.Close()
\t\tsocksUDPListener = nil
\t}
\tsocksMux.Unlock()

\thttpMux.Lock()
\tif httpListener != nil {
\t\t_ = httpListener.Close()
\t\thttpListener = nil
\t}
\thttpMux.Unlock()

\tredirMux.Lock()
\tif redirListener != nil {
\t\t_ = redirListener.Close()
\t\tredirListener = nil
\t}
\tif redirUDPListener != nil {
\t\t_ = redirUDPListener.Close()
\t\tredirUDPListener = nil
\t}
\tredirMux.Unlock()

\ttproxyMux.Lock()
\tif tproxyListener != nil {
\t\t_ = tproxyListener.Close()
\t\ttproxyListener = nil
\t}
\tif tproxyUDPListener != nil {
\t\t_ = tproxyUDPListener.Close()
\t\ttproxyUDPListener = nil
\t}
\ttproxyMux.Unlock()

\ttunnelMux.Lock()
\tfor key, listener := range tunnelTCPListeners {
\t\t_ = listener.Close()
\t\tdelete(tunnelTCPListeners, key)
\t}
\tfor key, listener := range tunnelUDPListeners {
\t\t_ = listener.Close()
\t\tdelete(tunnelUDPListeners, key)
\t}
\ttunnelMux.Unlock()

\tinboundMux.Lock()
\tfor name, listener := range inboundListeners {
\t\t_ = listener.Close()
\t\tdelete(inboundListeners, name)
\t}
\tinboundMux.Unlock()

\tssMux.Lock()
\tif shadowSocksListener != nil {
\t\t_ = shadowSocksListener.Close()
\t\tshadowSocksListener = nil
\t}
\tssMux.Unlock()

\tvmessMux.Lock()
\tif vmessListener != nil {
\t\t_ = vmessListener.Close()
\t\tvmessListener = nil
\t}
\tvmessMux.Unlock()

\ttuicMux.Lock()
\tif tuicListener != nil {
\t\t_ = tuicListener.Close()
\t\ttuicListener = nil
\t}
\ttuicMux.Unlock()

\ttunMux.Lock()
\tcloseTunListener()
\ttunMux.Unlock()
}
"""
if old not in text:
    raise SystemExit("listener Cleanup function shape not found")
text = text.replace(old, new, 1)

global_old = """\ttuicMux    sync.Mutex

\tLastTunConf  LC.Tun
"""
global_new = """\ttuicMux    sync.Mutex
\tsettingsMux sync.RWMutex

\tLastTunConf  LC.Tun
"""
if global_old not in text:
    raise SystemExit("listener settings mutex shape not found")
text = text.replace(global_old, global_new, 1)

get_tun_old = """func GetTunConf() LC.Tun {
\tif tunLister == nil {
\t\treturn LastTunConf
\t}
\treturn tunLister.Config()
}
"""
get_tun_new = """func GetTunConf() LC.Tun {
\ttunMux.Lock()
\tdefer tunMux.Unlock()
\tif tunLister == nil {
\t\treturn LastTunConf
\t}
\treturn tunLister.Config()
}
"""
if get_tun_old not in text:
    raise SystemExit("GetTunConf shape not found")
text = text.replace(get_tun_old, get_tun_new, 1)

get_tuic_old = """func GetTuicConf() LC.TuicServer {
\tif tuicListener == nil {
\t\treturn LC.TuicServer{Enable: false}
\t}
\treturn tuicListener.Config()
}
"""
get_tuic_new = """func GetTuicConf() LC.TuicServer {
\ttuicMux.Lock()
\tdefer tuicMux.Unlock()
\tif tuicListener == nil {
\t\treturn LC.TuicServer{Enable: false}
\t}
\treturn tuicListener.Config()
}
"""
if get_tuic_old not in text:
    raise SystemExit("GetTuicConf shape not found")
text = text.replace(get_tuic_old, get_tuic_new, 1)

settings_old = """func AllowLan() bool {
\treturn allowLan
}

func BindAddress() string {
\treturn bindAddress
}

func SetAllowLan(al bool) {
\tallowLan = al
}

func SetBindAddress(host string) {
\tbindAddress = host
}
"""
settings_new = """func AllowLan() bool {
\tsettingsMux.RLock()
\tdefer settingsMux.RUnlock()
\treturn allowLan
}

func BindAddress() string {
\tsettingsMux.RLock()
\tdefer settingsMux.RUnlock()
\treturn bindAddress
}

func SetAllowLan(al bool) {
\tsettingsMux.Lock()
\tallowLan = al
\tsettingsMux.Unlock()
}

func SetBindAddress(host string) {
\tsettingsMux.Lock()
\tbindAddress = host
\tsettingsMux.Unlock()
}
"""
if settings_old not in text:
    raise SystemExit("listener settings accessor shape not found")
text = text.replace(settings_old, settings_new, 1)

gen_addr_old = """func genAddr(host string, port int, allowLan bool) string {
\tif allowLan {
\t\tif host == "*" {
\t\t\treturn fmt.Sprintf(":%d", port)
\t\t}
\t\treturn fmt.Sprintf("%s:%d", host, port)
\t}

\treturn fmt.Sprintf("127.0.0.1:%d", port)
}
"""
gen_addr_new = """func genAddr(_ string, port int, _ bool) string {
\tsettingsMux.RLock()
\thost := bindAddress
\tlan := allowLan
\tsettingsMux.RUnlock()
\tif lan {
\t\tif host == "*" {
\t\t\treturn fmt.Sprintf(":%d", port)
\t\t}
\t\treturn fmt.Sprintf("%s:%d", host, port)
\t}

\treturn fmt.Sprintf("127.0.0.1:%d", port)
}
"""
if gen_addr_old not in text:
    raise SystemExit("genAddr shape not found")
text = text.replace(gen_addr_old, gen_addr_new, 1)

ports_marker = """// GetPorts return the ports of proxy servers
func GetPorts() *Ports {
\tports := &Ports{}
"""
ports_replacement = """// GetPorts return the ports of proxy servers
func GetPorts() *Ports {
\t// Cleanup uses the same lock order. Taking a stable snapshot prevents
\t// controller /configs requests from racing with listener teardown.
\tmixedMux.Lock()
\tdefer mixedMux.Unlock()
\tsocksMux.Lock()
\tdefer socksMux.Unlock()
\thttpMux.Lock()
\tdefer httpMux.Unlock()
\tredirMux.Lock()
\tdefer redirMux.Unlock()
\ttproxyMux.Lock()
\tdefer tproxyMux.Unlock()
\tssMux.Lock()
\tdefer ssMux.Unlock()
\tvmessMux.Lock()
\tdefer vmessMux.Unlock()

\tports := &Ports{}
"""
if ports_marker not in text:
    raise SystemExit("GetPorts shape not found")
text = text.replace(ports_marker, ports_replacement, 1)

path.write_text(text, encoding="utf-8")
