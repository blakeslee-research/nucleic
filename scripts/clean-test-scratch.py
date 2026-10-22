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
Before the test process rooted the knowledge manager in a temp directory
(`TestProcessGuards.knowledgeRoot`), every test AppStore created these.
"""

from pathlib import Path
import shutil
import sqlite3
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


def list_stray_knowledge_stores():
    registry = APP_SUPPORT / "nucleic.sqlite"
    projects = APP_SUPPORT / "projects"
    if not projects.is_dir():
        return 0
    if not registry.is_file():
        print("no project registry at %s; refusing to guess" % registry, file=sys.stderr)
        return 2
    try:
        db = sqlite3.connect("file:%s?mode=ro" % registry, uri=True)
        try:
            known = {row[0].lower() for row in db.execute("SELECT id FROM project")}
        finally:
            db.close()
    except sqlite3.Error as error:
        print("cannot read the project registry (%s); refusing to guess" % error, file=sys.stderr)
        return 2
    for candidate in sorted(projects.iterdir()):
        if (
            candidate.is_dir()
            and not candidate.is_symlink()
            and is_uuid(candidate.name)
            and candidate.name.lower() not in known
            and {child.name for child in candidate.iterdir()} <= KNOWLEDGE_FILES
        ):
            print(candidate)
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
    raise SystemExit(remove_stale_test_roots())
