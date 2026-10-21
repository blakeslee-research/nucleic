#!/usr/bin/env python3
"""Remove stale GitTestRepo scratch roots from ~/.nucleic/control."""

from pathlib import Path
import shutil
import time


control_root = Path.home() / ".nucleic" / "control"
if not control_root.is_dir():
    raise SystemExit(0)

cutoff = time.time() - 24 * 60 * 60
for candidate in control_root.iterdir():
    if (
        candidate.name.startswith("nucleic-tests-")
        and candidate.is_dir()
        and not candidate.is_symlink()
        and candidate.stat().st_mtime < cutoff
    ):
        print(candidate)
        shutil.rmtree(candidate)
