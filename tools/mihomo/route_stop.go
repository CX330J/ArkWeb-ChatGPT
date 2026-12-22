package route

// Embedded external-controller lifecycle for the OHOS c-shared core.
// The build copies this file to hub/route/stop_embed.go.
//
// patch_route_lifecycle.py rewires hub/route/server.go to these helpers:
//   - every controller slot records its raw listener, so a stop closes the
//     bound socket itself instead of relying on Serve's deferred Close;
//   - every start goroutine is tracked until its listener is either published
//     for the live generation or closed, and stopEmbedServers waits for that,
//     so a rapid Stop -> Start never meets EADDRINUSE from a stale bind;
//   - StartEmbedServer returns the TCP external-controller bind result, so the
//     host sees a dead controller as a failed start.
//
// patch_embed_config_update.py routes PUT /configs through
// applyControllerConfig, which hands the reload to the host-registered
// EmbedConfigApplier so it runs under the host's lifecycle lock.

import (
	"context"
	"errors"
	"fmt"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/log"

	"github.com/metacubex/http"
)

// embedServerStopTimeout bounds how long a stop waits for start goroutines
// that are still binding. Loopback binds finish in microseconds; the bound
// only keeps a wedged goroutine from hanging the host's stop call forever.
const embedServerStopTimeout = 3 * time.Second

var (
	errStaleController      = errors.New("external controller start was superseded by a stop")
	errEmbedConfigNoApplier = errors.New("config update unavailable: host did not register a lifecycle applier")
	errEmbedConfigStale     = errors.New("config update rejected: core stopped or restarted after the request was accepted")
)

// controllerSlot is one live controller server and the raw listener it serves.
type controllerSlot struct {
	server   *http.Server
	listener net.Listener
}

func (s controllerSlot) close() {
	if s.server != nil {
		_ = s.server.Close()
	}
	// Closing the raw listener releases the port synchronously even when Serve
	// has not tracked it yet. A repeated Close only returns an ignored error.
	if s.listener != nil {
		_ = s.listener.Close()
	}
}

// bindPhase tracks one start goroutine from launch until its listener is
// either published for its generation or closed.
type bindPhase struct {
	once   sync.Once
	done   chan struct{}
	result chan<- error
}

var (
	serverLifecycleMu sync.Mutex
	serverGeneration  uint64
	pendingBinds      = map[*bindPhase]struct{}{}
)

// newBindPhaseLocked registers a start goroutine. Caller holds serverLifecycleMu.
func newBindPhaseLocked(result chan<- error) *bindPhase {
	phase := &bindPhase{done: make(chan struct{}), result: result}
	pendingBinds[phase] = struct{}{}
	return phase
}

// finish reports the bind result once and releases stopEmbedServers. Start
// functions defer finish(nil) as the "holds no unpublished socket" fallback,
// so only the first, explicit call carries a result. Callers must not hold
// serverLifecycleMu.
func (p *bindPhase) finish(err error) {
	if p == nil {
		return
	}
	p.once.Do(func() {
		if p.result != nil {
			p.result <- err // buffered(1), single sender: never blocks
		}
		serverLifecycleMu.Lock()
		delete(pendingBinds, p)
		serverLifecycleMu.Unlock()
		close(p.done)
	})
}

func listenError(addr string, err error) error {
	return fmt.Errorf("external controller listen %s: %w", addr, err)
}

func serverGenerationCurrent(generation uint64) bool {
	serverLifecycleMu.Lock()
	defer serverLifecycleMu.Unlock()
	return generation == serverGeneration
}

// publishServer stores server and its raw listener for generation. If a stop
// or newer start superseded generation, it closes the listener and returns
// false, so a bind phase never ends while its socket is still bound.
func publishServer(slot *controllerSlot, generation uint64, server *http.Server, l net.Listener) bool {
	serverLifecycleMu.Lock()
	current := generation == serverGeneration
	if current {
		*slot = controllerSlot{server: server, listener: l}
	}
	serverLifecycleMu.Unlock()
	if !current {
		_ = server.Close()
		_ = l.Close()
	}
	return current
}

func clearServer(slot *controllerSlot, server *http.Server) {
	serverLifecycleMu.Lock()
	if slot.server == server {
		*slot = controllerSlot{}
	}
	serverLifecycleMu.Unlock()
}

// reCreateServer synchronously tears down every older controller, then starts
// a new generation. httpResult, when non-nil, receives the TCP controller's
// bind result exactly once.
func reCreateServer(cfg *Config, httpResult chan<- error) {
	stopEmbedServers()

	serverLifecycleMu.Lock()
	serverGeneration++
	generation := serverGeneration
	httpPhase := newBindPhaseLocked(httpResult)
	tlsPhase := newBindPhaseLocked(nil)
	unixPhase := newBindPhaseLocked(nil)
	var pipePhase *bindPhase
	if inbound.SupportNamedPipe {
		pipePhase = newBindPhaseLocked(nil)
	}
	serverLifecycleMu.Unlock()

	go start(cfg, generation, httpPhase)
	go startTLS(cfg, generation, tlsPhase)
	go startUnix(cfg, generation, unixPhase)
	if pipePhase != nil {
		go startPipe(cfg, generation, pipePhase)
	}
}

// stopEmbedServers invalidates the live generation, closes every published
// controller server and raw listener, and waits until every in-flight start
// goroutine has either published (and was closed here) or closed its own
// stale listener. On return no older controller socket is still bound,
// unless the wait hit embedServerStopTimeout (logged).
func stopEmbedServers() {
	serverLifecycleMu.Lock()
	serverGeneration++
	slots := []controllerSlot{httpServer, tlsServer, unixServer, pipeServer}
	httpServer, tlsServer, unixServer, pipeServer = controllerSlot{}, controllerSlot{}, controllerSlot{}, controllerSlot{}
	pending := make([]*bindPhase, 0, len(pendingBinds))
	for phase := range pendingBinds {
		pending = append(pending, phase)
	}
	serverLifecycleMu.Unlock()

	for _, slot := range slots {
		slot.close()
	}
	if len(pending) == 0 {
		return
	}
	deadline := time.NewTimer(embedServerStopTimeout)
	defer deadline.Stop()
	for i, phase := range pending {
		select {
		case <-phase.done:
		case <-deadline.C:
			log.Warnln("External controller stop timed out with %d start(s) still binding", len(pending)-i)
			return
		}
	}
}

// StartEmbedServer recreates the embedded controller and waits for the TCP
// external-controller bind result. An empty cfg.Addr reports success.
func StartEmbedServer(cfg *Config, timeout time.Duration) error {
	result := make(chan error, 1)
	reCreateServer(cfg, result)
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case err := <-result:
		return err
	case <-timer.C:
		return fmt.Errorf("external controller %s did not bind within %s", cfg.Addr, timeout)
	}
}

// StopEmbedServer invalidates in-flight controller starts and synchronously
// closes every external-controller listener created by ReCreateServer.
func StopEmbedServer() {
	stopEmbedServers()
}

// EmbedConfigApplier applies a config accepted on PUT /configs. The host must
// take its lifecycle lock, then call current() and apply only if it returns
// true. current reports whether the controller generation that accepted the
// request is still live, so a request that raced MihomoStop (or a Stop ->
// Start cycle) never rebinds listeners on a stopped or newer core.
type EmbedConfigApplier func(current func() bool, cfg *config.Config, force bool) error

var embedConfigApplier atomic.Pointer[EmbedConfigApplier]

func SetEmbedConfigApplier(fn EmbedConfigApplier) {
	if fn == nil {
		embedConfigApplier.Store(nil)
		return
	}
	embedConfigApplier.Store(&fn)
}

type serverGenerationKey struct{}

// withServerGeneration tags every request with the generation of the
// controller server that accepted it.
func withServerGeneration(generation uint64, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), serverGenerationKey{}, generation)))
	})
}

// applyControllerConfig is the only path from PUT /configs to ApplyConfig.
// Embed mode fails closed when the host has not registered an applier.
func applyControllerConfig(r *http.Request, cfg *config.Config, force bool) error {
	applier := embedConfigApplier.Load()
	if applier == nil {
		if embedMode {
			return errEmbedConfigNoApplier
		}
		executor.ApplyConfig(cfg, force)
		return nil
	}
	generation, tagged := r.Context().Value(serverGenerationKey{}).(uint64)
	current := func() bool { return tagged && serverGenerationCurrent(generation) }
	if !current() {
		return errEmbedConfigStale
	}
	return (*applier)(current, cfg, force)
}
