package route

// Host-side regression tests for route_stop.go (copied to hub/route/stop_embed.go)
// and the patched server.go.
// The OHOS build never compiles *_test.go files. Run on the build copy:
//   copy to hub/route/stop_embed_test.go, then: go test ./hub/route -run Embed

import (
	"context"
	"errors"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/config"

	"github.com/metacubex/http"
	"github.com/metacubex/http/httptest"
)

func freeLoopbackAddr(t *testing.T) string {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := l.Addr().String()
	_ = l.Close()
	return addr
}

func dialable(addr string) bool {
	c, err := net.DialTimeout("tcp", addr, 200*time.Millisecond)
	if err != nil {
		return false
	}
	_ = c.Close()
	return true
}

// Rapid Stop -> Start on the same port must never hit EADDRINUSE, and after
// every Stop the port must already be closed (synchronous teardown).
func TestEmbedRapidStopStartRebindsSamePort(t *testing.T) {
	SetEmbedMode(true)
	defer StopEmbedServer()
	addr := freeLoopbackAddr(t)
	for i := 0; i < 200; i++ {
		if err := StartEmbedServer(&Config{Addr: addr, Secret: "s"}, 2*time.Second); err != nil {
			t.Fatalf("cycle %d: start failed: %v", i, err)
		}
		if !dialable(addr) {
			t.Fatalf("cycle %d: controller not accepting after start", i)
		}
		StopEmbedServer()
		if dialable(addr) {
			t.Fatalf("cycle %d: controller still accepting after synchronous stop", i)
		}
	}
}

// Stop issued while a start goroutine may still be inside Listen must leave
// no bound socket behind once it returns.
func TestEmbedStopDuringInFlightBindReleasesPort(t *testing.T) {
	SetEmbedMode(true)
	defer StopEmbedServer()
	addr := freeLoopbackAddr(t)
	for i := 0; i < 200; i++ {
		ReCreateServer(&Config{Addr: addr})
		StopEmbedServer()
		l, err := net.Listen("tcp", addr)
		if err != nil {
			t.Fatalf("cycle %d: port still bound after stop: %v", i, err)
		}
		_ = l.Close()
	}
}

func TestEmbedStartReportsBindFailure(t *testing.T) {
	SetEmbedMode(true)
	defer StopEmbedServer()
	blocker, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer blocker.Close()
	err = StartEmbedServer(&Config{Addr: blocker.Addr().String()}, 2*time.Second)
	if err == nil || !strings.Contains(err.Error(), "external controller listen") {
		t.Fatalf("expected bind failure, got %v", err)
	}
}

func TestEmbedStartWithoutAddrSucceeds(t *testing.T) {
	SetEmbedMode(true)
	defer StopEmbedServer()
	if err := StartEmbedServer(&Config{}, time.Second); err != nil {
		t.Fatalf("empty controller address must not fail start: %v", err)
	}
}

func TestEmbedConfigPutFailsClosedWithoutApplier(t *testing.T) {
	SetEmbedMode(true)
	SetEmbedConfigApplier(nil)
	r := httptest.NewRequest(http.MethodPut, "/configs", nil)
	if err := applyControllerConfig(r, &config.Config{}, false); !errors.Is(err, errEmbedConfigNoApplier) {
		t.Fatalf("expected fail-closed error, got %v", err)
	}
}

// A PUT accepted by generation N must be rejected once Stop (or Stop -> Start)
// moved the controller to a newer generation, and the applier must never run.
func TestEmbedConfigPutRejectedAfterStop(t *testing.T) {
	SetEmbedMode(true)
	defer SetEmbedConfigApplier(nil)
	var applied atomic.Int32
	SetEmbedConfigApplier(func(current func() bool, cfg *config.Config, force bool) error {
		if !current() {
			return errors.New("stale")
		}
		applied.Add(1)
		return nil
	})

	serverLifecycleMu.Lock()
	generation := serverGeneration
	serverLifecycleMu.Unlock()
	r := httptest.NewRequest(http.MethodPut, "/configs", nil)
	r = r.WithContext(context.WithValue(r.Context(), serverGenerationKey{}, generation))
	if err := applyControllerConfig(r, &config.Config{}, false); err != nil {
		t.Fatalf("live-generation PUT must reach the applier: %v", err)
	}
	StopEmbedServer()
	if err := applyControllerConfig(r, &config.Config{}, false); !errors.Is(err, errEmbedConfigStale) {
		t.Fatalf("expected stale rejection after stop, got %v", err)
	}
	untagged := httptest.NewRequest(http.MethodPut, "/configs", nil)
	if err := applyControllerConfig(untagged, &config.Config{}, false); !errors.Is(err, errEmbedConfigStale) {
		t.Fatalf("untagged request must be rejected, got %v", err)
	}
	if got := applied.Load(); got != 1 {
		t.Fatalf("applier ran %d times, want 1", got)
	}
}

// The embed-mode router registers exactly PUT /configs, not PATCH or geo.
func TestEmbedConfigRouterAllowsOnlyPut(t *testing.T) {
	SetEmbedMode(true)
	h := configRouter()
	for _, c := range []struct {
		method, path string
		allowed      bool
	}{
		{http.MethodPut, "/", true},
		{http.MethodPatch, "/", false},
		{http.MethodPost, "/geo", false},
	} {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, httptest.NewRequest(c.method, c.path, strings.NewReader("{")))
		routed := w.Code != http.StatusMethodNotAllowed && w.Code != http.StatusNotFound
		if routed != c.allowed {
			t.Fatalf("%s %s: status %d, allowed=%v", c.method, c.path, w.Code, c.allowed)
		}
	}
}
