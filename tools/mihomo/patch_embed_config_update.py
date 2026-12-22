"""Allow authenticated config PUTs in the loopback embedded controller.

Two edits to hub/route/configs.go, applied together or not at all:
  1. register PUT /configs in embed mode (geo and PATCH stay disabled);
  2. route updateConfigs through applyControllerConfig (stop_embed.go), so the
     reload runs under the host's lifecycleMu and is rejected once the
     controller generation that accepted the request has been stopped.

Without edit 2 a PUT that is already in flight when MihomoStop runs could call
executor.ApplyConfig after Stop and rebind listeners on a stopped core.
"""

import sys
from pathlib import Path

ROUTE_BEFORE = '''\tr.Get("/", getConfigs)
\tif !embedMode { // disallow update/patch configs in embed mode
\t\tr.Put("/", updateConfigs)
'''
ROUTE_AFTER = '''\tr.Get("/", getConfigs)
\tr.Put("/", updateConfigs)
\tif !embedMode { // disallow geo and patch updates in embed mode
'''

APPLY_BEFORE = '''\texecutor.ApplyConfig(cfg, force)
\trender.NoContent(w, r)
}
'''
APPLY_AFTER = '''\t// Serialized with MihomoStart/MihomoStop by the host lifecycle applier.
\tif err = applyControllerConfig(r, cfg, force); err != nil {
\t\trender.Status(r, http.StatusServiceUnavailable)
\t\trender.JSON(w, r, newError(err.Error()))
\t\treturn
\t}
\trender.NoContent(w, r)
}
'''


def patch(root: Path) -> None:
    target = root / "hub" / "route" / "configs.go"
    original = target.read_text(encoding="utf-8")
    if (original.count(ROUTE_AFTER) == 1 and ROUTE_BEFORE not in original and
            original.count(APPLY_AFTER) == 1 and "executor.ApplyConfig(" not in original):
        return
    if (original.count(ROUTE_BEFORE) != 1 or ROUTE_AFTER in original or
            original.count(APPLY_BEFORE) != 1 or original.count("executor.ApplyConfig(") != 1):
        raise ValueError("Unexpected embed config route. Review the upstream source before patching.")
    patched = original.replace(ROUTE_BEFORE, ROUTE_AFTER, 1).replace(APPLY_BEFORE, APPLY_AFTER, 1)
    target.chmod(0o644)
    target.write_text(patched, encoding="utf-8", newline="")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: patch_embed_config_update.py <copied-mihomo-source>")
    patch(Path(sys.argv[1]).resolve())
