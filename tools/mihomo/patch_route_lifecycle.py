"""Wire hub/route/server.go to the embedded controller lifecycle helpers.

The helpers live in route_stop.go, which the build copies to
hub/route/stop_embed.go. This patch:
  * stores each controller as a controllerSlot (http.Server + raw listener);
  * makes ReCreateServer stop older controllers synchronously and start a new
    generation whose start goroutines are tracked as bind phases;
  * reports the TCP controller bind result and closes stale listeners before
    a bind phase ends, so stopEmbedServers can wait for every bound socket;
  * tags each controller request with its server generation (PUT /configs).

Every replacement must match the upstream v1.19.34 shape exactly once. A
mismatch exits non-zero and leaves the file untouched. Re-running on an
already patched file is a no-op.
"""

import sys
from pathlib import Path

MARKER = "publishServer(&httpServer, generation, server, l)"


def replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise SystemExit(f"route lifecycle patch: {label} shape matched {count} times, expected 1")
    return text.replace(old, new, 1)


def start_head(name: str, slot: str) -> tuple:
    old = f"""func {name}(cfg *Config) {{
\t// first stop existing server
\tif {slot} != nil {{
\t\t_ = {slot}.Close()
\t\t{slot} = nil
\t}}
"""
    new = f"""func {name}(cfg *Config, generation uint64, phase *bindPhase) {{
\t// Every exit releases stopEmbedServers; an explicit finish wins.
\tdefer phase.finish(nil)
\t// reCreateServer already closed older servers synchronously.
\tif !serverGenerationCurrent(generation) {{
\t\tphase.finish(errStaleController)
\t\treturn
\t}}
"""
    return old, new


def serve_block(slot: str, serve_arg: str, message: str) -> tuple:
    old = f"""\t\t{slot} = server
\t\tif err = server.Serve({serve_arg}); err != nil {{
\t\t\tlog.Errorln("{message}: %s", err)
\t\t}}
"""
    new = f"""\t\tif !publishServer(&{slot}, generation, server, l) {{
\t\t\tphase.finish(errStaleController)
\t\t\treturn
\t\t}}
\t\tphase.finish(nil)
\t\tif err = server.Serve({serve_arg}); err != nil {{
\t\t\tlog.Errorln("{message}: %s", err)
\t\t}}
\t\tclearServer(&{slot}, server)
"""
    return old, new


def patch(root: Path) -> None:
    path = root / "hub" / "route" / "server.go"
    text = path.read_text(encoding="utf-8")
    if MARKER in text:
        return

    text = replace_once(text, """\thttpServer *http.Server
\ttlsServer  *http.Server
\tunixServer *http.Server
\tpipeServer *http.Server
""", """\t// Guarded by serverLifecycleMu (stop_embed.go).
\thttpServer controllerSlot
\ttlsServer  controllerSlot
\tunixServer controllerSlot
\tpipeServer controllerSlot
""", "controller globals")

    text = replace_once(text, """func ReCreateServer(cfg *Config) {
\tgo start(cfg)
\tgo startTLS(cfg)
\tgo startUnix(cfg)
\tif inbound.SupportNamedPipe {
\t\tgo startPipe(cfg)
\t}
}
""", """func ReCreateServer(cfg *Config) {
\treCreateServer(cfg, nil)
}
""", "ReCreateServer")

    for name, slot in (("start", "httpServer"), ("startTLS", "tlsServer"),
                       ("startUnix", "unixServer"), ("startPipe", "pipeServer")):
        old, new = start_head(name, slot)
        text = replace_once(text, old, new, f"{name} head")

    # Report the TCP controller bind failure instead of only logging it.
    text = replace_once(text, """\t\tl, err := lc.Listen(context.Background(), "tcp", cfg.Addr)
\t\tif err != nil {
\t\t\tlog.Errorln("External controller listen error: %s", err)
\t\t\treturn
\t\t}
""", """\t\tl, err := lc.Listen(context.Background(), "tcp", cfg.Addr)
\t\tif err != nil {
\t\t\tlog.Errorln("External controller listen error: %s", err)
\t\t\tphase.finish(listenError(cfg.Addr, err))
\t\t\treturn
\t\t}
""", "start listen error")

    text = replace_once(text, """\t\t\tHandler: router(cfg.IsDebug, cfg.Secret, cfg.DohServer, cfg.Cors),
\t\t}
\t\thttpServer = server
""", """\t\t\tHandler: withServerGeneration(generation, router(cfg.IsDebug, cfg.Secret, cfg.DohServer, cfg.Cors)),
\t\t}
\t\thttpServer = server
""", "start handler")
    text = replace_once(text, """\t\t\tHandler: router(cfg.IsDebug, cfg.Secret, cfg.DohServer, cfg.Cors),
\t\t}
\t\ttlsServer = server
""", """\t\t\tHandler: withServerGeneration(generation, router(cfg.IsDebug, cfg.Secret, cfg.DohServer, cfg.Cors)),
\t\t}
\t\ttlsServer = server
""", "startTLS handler")
    text = replace_once(text, """\t\t\tHandler: router(cfg.IsDebug, "", cfg.DohServer, cfg.Cors),
\t\t}
\t\tunixServer = server
""", """\t\t\tHandler: withServerGeneration(generation, router(cfg.IsDebug, "", cfg.DohServer, cfg.Cors)),
\t\t}
\t\tunixServer = server
""", "startUnix handler")
    text = replace_once(text, """\t\t\tHandler: router(cfg.IsDebug, "", cfg.DohServer, cfg.Cors),
\t\t}
\t\tpipeServer = server
""", """\t\t\tHandler: withServerGeneration(generation, router(cfg.IsDebug, "", cfg.DohServer, cfg.Cors)),
\t\t}
\t\tpipeServer = server
""", "startPipe handler")

    for slot, arg, message in (
        ("httpServer", "l", "External controller serve error"),
        ("tlsServer", "tls.NewListener(l, tlsConfig)", "External controller tls serve error"),
        ("unixServer", "l", "External controller unix serve error"),
        ("pipeServer", "l", "External controller pipe serve error"),
    ):
        old, new = serve_block(slot, arg, message)
        text = replace_once(text, old, new, f"{slot} serve")

    if "router(cfg.IsDebug" in text.replace("withServerGeneration(generation, router(cfg.IsDebug", ""):
        raise SystemExit("route lifecycle patch: untagged controller handler remains")
    path.write_text(text, encoding="utf-8", newline="")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: patch_route_lifecycle.py <copied-mihomo-source>")
    patch(Path(sys.argv[1]).resolve())
