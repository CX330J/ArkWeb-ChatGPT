"""Give real TCP forwarding enough time for a complete cellular proxy chain."""

import os
import sys
from pathlib import Path

ORIGINAL = "context.WithTimeout(context.Background(), C.DefaultTCPTimeout)"
PATCHED = "context.WithTimeout(context.Background(), 12*time.Second)"


def patch(source_root: Path) -> None:
    target = source_root / "tunnel" / "tunnel.go"
    original = target.read_bytes()
    text = original.decode("utf-8")
    if text.count(ORIGINAL) == 0 and text.count(PATCHED) == 1:
        return
    if text.count(ORIGINAL) != 1 or PATCHED in text:
        raise ValueError("Unexpected TCP forwarding context. Review the upstream source before patching.")
    # The caller copies upstream into its private build directory first.
    # Module-cache files can retain a read-only bit on the copied file.
    os.chmod(target, 0o644)
    target.write_bytes(original.replace(ORIGINAL.encode(), PATCHED.encode(), 1))


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: patch_forward_timeout.py <copied-mihomo-source>")
    patch(Path(sys.argv[1]).resolve())
