"""Add bounded numeric timings for chained dialing and URL-test stages."""

import os
import sys
from pathlib import Path


def replace_once(text: str, before: str, after: str) -> str:
    if text.count(before) != 1:
        raise ValueError("Unexpected upstream timing location. Review the source before patching.")
    return text.replace(before, after, 1)


def http_source(text: str) -> str:
    marker = "MuseChainTiming"
    if marker in text:
        return text
    text = replace_once(text, '\t"strconv"\n', '\t"strconv"\n\t"sync/atomic"\n\t"time"\n')
    text = replace_once(text, '\t"github.com/metacubex/mihomo/component/ca"\n',
                        '\t"github.com/metacubex/mihomo/component/ca"\n\t"github.com/metacubex/mihomo/log"\n')
    text = replace_once(text, "type Http struct {", "var museChainTraceCount atomic.Uint32\n\ntype Http struct {")
    text = replace_once(text,
        "\tc, err := h.dialer.DialContext(ctx, \"tcp\", h.addr)\n",
        '''\ttraceStarted := time.Now()
\ttraceID := uint32(0)
\tif h.option.DialerProxy != "" {
\t\ttraceID = museChainTraceCount.Add(1)
\t}
\ttransitMs := int64(-1)
\tdefer func() {
\t\tif traceID > 0 && traceID <= 16 {
\t\t\tlog.Infoln("MuseChainTiming id=%d transitMs=%d totalMs=%d ok=%t",
\t\t\t\ttraceID, transitMs, time.Since(traceStarted).Milliseconds(), err == nil)
\t\t}
\t}()
\tc, err := h.dialer.DialContext(ctx, "tcp", h.addr)
\ttransitMs = time.Since(traceStarted).Milliseconds()
''')
    return text


def adapter_source(text: str) -> str:
    marker = "MuseProbeTiming"
    if marker in text:
        return text
    text = replace_once(text, 'import (\n', 'import (\n\tstdatomic "sync/atomic"\n')
    text = replace_once(text, "// URLTest get the delay for the specified URL",
                        "var museProbeTraceCount stdatomic.Uint32\n\n// URLTest get the delay for the specified URL")
    text = replace_once(text, "\tvar satisfied bool\n", '''\ttraceID := museProbeTraceCount.Add(1)
\ttraceStarted := time.Now()
\tdialMs, firstHeadMs := int64(-1), int64(-1)
\tdefer func() {
\t\tif traceID <= 24 {
\t\t\tlog.Infoln("MuseProbeTiming id=%d dialMs=%d firstHeadMs=%d totalMs=%d reportedMs=%d ok=%t",
\t\t\t\ttraceID, dialMs, firstHeadMs, time.Since(traceStarted).Milliseconds(), t, err == nil)
\t\t}
\t}()
\tvar satisfied bool
''')
    text = replace_once(text, "\tinstance, err := p.DialContext(ctx, &addr)\n",
                        "\tinstance, err := p.DialContext(ctx, &addr)\n\tdialMs = time.Since(traceStarted).Milliseconds()\n")
    text = replace_once(text, "\tresp, err := client.Do(req)\n",
                        "\tfirstHeadStarted := time.Now()\n\tresp, err := client.Do(req)\n\tfirstHeadMs = time.Since(firstHeadStarted).Milliseconds()\n")
    return text


def cancellation_source(text: str) -> str:
    original = "context.WithTimeout(context.Background(), time.Millisecond*time.Duration(timeout))"
    modified = "context.WithTimeout(r.Context(), time.Millisecond*time.Duration(timeout))"
    if modified in text and original not in text:
        return text
    return replace_once(text, original, modified)


def patch(root: Path) -> None:
    changes = []
    for name, transform in [
        ("adapter/outbound/http.go", http_source),
        ("adapter/adapter.go", adapter_source),
        ("hub/route/proxies.go", cancellation_source),
    ]:
        path = root / name
        original = path.read_bytes()
        modified = transform(original.decode("utf-8")).encode("utf-8")
        changes.append((path, original, modified))
    for path, original, modified in changes:
        if original != modified:
            os.chmod(path, 0o644)
            path.write_bytes(modified)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: patch_chain_timing.py <copied-mihomo-source>")
    patch(Path(sys.argv[1]).resolve())
