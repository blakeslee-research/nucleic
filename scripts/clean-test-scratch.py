#!/usr/bin/env python3
"""Remove stale GitTestRepo scratch roots from ~/.nucleic/control.

`--list-stray-knowledge-stores` is a separate, list-only mode: it prints project data
directories under ~/Library/Application Support/Nucleic/projects that look like leftovers of
test runs, and then exits. It never deletes anything, and nothing in this script ever deletes
under Application Support.

A directory is a candidate when ALL of these hold:
  * its name is a UUID;
  * it holds only knowledge.sqlite / knowledge.sqlite-wal / knowledge.sqlite-shm (a real project
    that ever used Obsidian sync also has an `obsidian/` directory, so it is not a candidate);
  * its UUID is absent from the `project` table of the app's nucleic.sqlite (opened read-only).

`--move-stray-knowledge-stores` (`make move-stray-knowledge-stores`) moves exactly the directories
the list mode reports (same rule, same code) into
`<data root>/stray-knowledge-stores-<YYYYMMDD-HHMMSS>/<original name>` with a same-volume rename.
It never deletes. The data root is the one the list mode uses (`~/Library/Application Support/
Nucleic`; NUCLEIC_DATA_DIR is not consulted, as in the list mode).
  make move-stray-knowledge-stores                     # dry run: count, size, destination
  make move-stray-knowledge-stores CONFIRM=1           # really move (quit Nucleic first)
  make move-stray-knowledge-stores CONFIRM=1 FORCE=1   # skip the running-app check
It refuses while any Nucleic / Nucleic Beta / Nucleic Canary process is running (`pgrep -x`)
unless FORCE=1. Each id is re-checked against the registry right before its rename, so a project
that became live is skipped. The holding folder gets MANIFEST.tsv (name, size, mtime) and a
RESTORE line; re-running moves only what is still stray and reuses a same-second folder.

Before the test process rooted the knowledge manager in a temp directory
(`TestProcessGuards.knowledgeRoot`), every test AppStore created these.
"""

from pathlib import Path
import os
import shutil
import sqlite3
import subprocess
import sys
import time
import uuid


APP_SUPPORT = Path.home() / "Library" / "Application Support" / "Nucleic"
KNOWLEDGE_FILES = {"knowledge.sqlite", "knowledge.sqlite-wal", "knowledge.sqlite-shm"}


def is_uuid(name):
    try:
        uuid.UUID(name)
        return True
    except ValueError:
        return False


def load_known_project_ids(app_support):
    """The live project ids (lowercased) from the registry, or an int exit code on failure."""
    registry = app_support / "nucleic.sqlite"
    if not registry.is_file():
        print("no project registry at %s; refusing to guess" % registry, file=sys.stderr)
        return 2
    try:
        db = sqlite3.connect("file:%s?mode=ro" % registry, uri=True)
        try:
            return {row[0].lower() for row in db.execute("SELECT id FROM project")}
        finally:
            db.close()
    except sqlite3.Error as error:
        print("cannot read the project registry (%s); refusing to guess" % error, file=sys.stderr)
        return 2


def is_stray(candidate, known):
    """The one detection rule, shared by the list and move modes."""
    try:
        return (
            candidate.is_dir()
            and not candidate.is_symlink()
            and is_uuid(candidate.name)
            and candidate.name.lower() not in known
            and {child.name for child in candidate.iterdir()} <= KNOWLEDGE_FILES
        )
    except OSError:
        return False


def find_stray_knowledge_stores(app_support):
    """Returns (strays, 0), or (None, exit_code) when the registry cannot be trusted."""
    projects = app_support / "projects"
    if not projects.is_dir():
        return [], 0
    known = load_known_project_ids(app_support)
    if isinstance(known, int):
        return None, known
    return [c for c in sorted(projects.iterdir()) if is_stray(c, known)], 0


def list_stray_knowledge_stores(app_support=None):
    strays, code = find_stray_knowledge_stores(app_support or APP_SUPPORT)
    for candidate in strays or []:
        print(candidate)
    return code


# ---- move-aside mode -------------------------------------------------------------------------
# Executable names of the apps that own the data root (scripts/package-app.sh). A process list
# cannot say which data root a process uses, so any running Nucleic app blocks the move: that
# errs on the safe side.
APP_PROCESS_NAMES = (
    "Nucleic", "Nucleic Beta", "Nucleic Canary", "nucleic", "nucleic-beta", "nucleic-canary",
)


def running_app_processes():
    """Names of running Nucleic apps, via `pgrep -x` (exact process name; macOS and Linux)."""
    running = []
    for name in APP_PROCESS_NAMES:
        try:
            found = subprocess.run(
                ["pgrep", "-x", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
            ).returncode == 0
        except OSError:
            found = False
        if found:
            running.append(name)
    return running


def tree_size(path):
    total = 0
    for child in path.iterdir():
        try:
            total += child.lstat().st_size
        except OSError:
            pass
    return total


def human(size):
    value = float(size)
    for unit in ("B", "KiB", "MiB", "GiB"):
        if value < 1024 or unit == "GiB":
            return "%d B" % value if unit == "B" else "%.1f %s" % (value, unit)
        value /= 1024


def move_stray_knowledge_stores(app_support=None, confirm=False, force=False, now=None,
                                running=running_app_processes):
    """Moves exactly what the list mode reports into <root>/stray-knowledge-stores-<stamp>/.

    Dry run unless `confirm`. Same-volume `rename` only; nothing is ever deleted.
    """
    app_support = app_support or APP_SUPPORT
    if not force:
        procs = running()
        if procs:
            print("refusing to run while %s is running (quit it, or set FORCE=1)"
                  % ", ".join(procs), file=sys.stderr)
            return 3
    strays, code = find_stray_knowledge_stores(app_support)
    if strays is None:
        return code
    stamp = time.strftime("%Y%m%d-%H%M%S", now or time.localtime())
    holding = app_support / ("stray-knowledge-stores-" + stamp)
    sizes = {c: tree_size(c) for c in strays}
    if not confirm:
        print("dry run: %d stray directories (%s) would move to %s; set CONFIRM=1 to move"
              % (len(strays), human(sum(sizes.values())), holding))
        return 0
    if not strays:
        print("moved 0 directories (0 B) to %s; skipped 0" % holding)
        return 0
    holding.mkdir(exist_ok=True)
    projects = app_support / "projects"
    if projects.stat().st_dev != holding.stat().st_dev:
        print("%s is on a different volume from %s; refusing a cross-volume move"
              % (projects, holding), file=sys.stderr)
        return 2
    manifest = holding / "MANIFEST.tsv"
    fresh = not manifest.exists()
    moved = skipped = moved_bytes = 0
    with open(manifest, "a") as out:
        if fresh:
            out.write("# RESTORE: mv '%s/<name>' '%s/<name>' (quit the app first); delete this "
                      "folder only once nothing is missed\n" % (holding, projects))
            out.write("# name\tsize_bytes\tmtime_utc\n")
        for candidate in strays:
            # Re-check immediately before the rename: it may have become live (or changed).
            known = load_known_project_ids(app_support)
            target = holding / candidate.name
            if isinstance(known, int) or not is_stray(candidate, known) or target.exists():
                skipped += 1
                continue
            try:
                mtime = candidate.stat().st_mtime
                os.rename(candidate, target)
            except OSError as error:
                print("skipped %s: %s" % (candidate.name, error), file=sys.stderr)
                skipped += 1
                continue
            out.write("%s\t%d\t%s\n" % (candidate.name, sizes[candidate], time.strftime(
                "%Y-%m-%dT%H:%M:%SZ", time.gmtime(mtime))))
            out.flush()
            moved += 1
            moved_bytes += sizes[candidate]
    print("moved %d directories (%s) to %s; skipped %d" % (moved, human(moved_bytes), holding, skipped))
    return 0


def remove_stale_test_roots():
    control_root = Path.home() / ".nucleic" / "control"
    if not control_root.is_dir():
        return 0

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
    return 0


if __name__ == "__main__":
    if "--list-stray-knowledge-stores" in sys.argv[1:]:
        raise SystemExit(list_stray_knowledge_stores())
    if "--move-stray-knowledge-stores" in sys.argv[1:]:
        raise SystemExit(move_stray_knowledge_stores(
            confirm="--confirm" in sys.argv[1:], force="--force" in sys.argv[1:]))
    raise SystemExit(remove_stale_test_roots())
