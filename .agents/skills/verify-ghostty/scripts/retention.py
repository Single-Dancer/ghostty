"""Reclaim abandoned raw Instruments recordings inside a verified session."""
import os
from pathlib import Path
import re
import subprocess
import sys
import time


def prune_instruments(work: Path):
    # Age and uid cannot identify a recording in the shared user temp directory.
    if sys.platform != "darwin":
        return
    cutoff = time.time() - 2 * 3600
    removed = 0
    for path in work.glob("instruments*.ktrace"):
        if not re.fullmatch(r"instruments[A-Za-z0-9]+\.ktrace", path.name):
            continue
        try:
            if path.is_symlink() or not path.is_file():
                continue
            st = path.stat()
            if st.st_uid != os.getuid() or st.st_mtime >= cutoff:
                continue
            status = subprocess.run(["lsof", "-nP", "-Fpn", str(path)], capture_output=True)
            if status.returncode != 1 or status.stdout or status.stderr:
                continue
            # Recheck age after lsof; never remove a recording that resumed.
            if path.stat().st_mtime >= cutoff:
                continue
            path.unlink()
            removed += st.st_blocks * 512
        except OSError as error:
            print(f"Skipped temporary recording {path.name}: {error}", file=sys.stderr)
    if removed:
        print(f"Removed {removed / 2**20:.1f} MiB of stale Instruments recordings", file=sys.stderr)
