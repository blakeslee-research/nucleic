#!/usr/bin/env python3
"""Report the pins that differ between the root Package.resolved and hydrangea/Package.resolved.

REPORT ONLY (OPT-0.11, owner decision X-5): the two packages resolve independently, so their pins
drift; aligning them is a later, deliberate step. This script lists every package whose pin is not
the same on both sides:

  differs    both files pin the package, with another version (or revision / branch)
  root-only  only the root Package.resolved pins it
  hydra-only only hydrangea/Package.resolved pins it

Only `differs` is drift: the app pins packages hydrangea does not use (GRDB, Sparkle, SwiftTerm), so
`root-only` rows are informational. Exit status: 0, unless --strict (then 1 when any pin `differs`) or
a file cannot be read (2). Read
only: it opens nothing but the two files named below (or the two given with --root / --hydrangea),
writes nothing and starts no process. Standard library only.

    python3 scripts/check-resolved-parity.py [--strict] [--json] [--root FILE] [--hydrangea FILE]
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]


def field(mapping: dict, name: str) -> str:
    """A string field; absent or JSON null reads as the empty string (never the text "None")."""
    value = mapping.get(name)
    return "" if value is None else str(value)


def load_pins(path: Path) -> dict[str, dict[str, str]]:
    """identity -> {"version", "revision", "branch", "location"} (empty string when absent)."""
    document = json.loads(path.read_text(encoding="utf-8"))
    if document.get("version") not in (2, 3):
        raise ValueError(f"{path}: unsupported Package.resolved version {document.get('version')!r}")
    pins: dict[str, dict[str, str]] = {}
    for pin in document.get("pins") or []:
        if not isinstance(pin, dict) or "identity" not in pin:
            raise ValueError(f"{path}: a pin without an identity")
        state = pin.get("state") or {}  # JSON null is as good as absent
        identity = str(pin["identity"]).lower()
        pins[identity] = {
            "version": field(state, "version"),
            "revision": field(state, "revision"),
            "branch": field(state, "branch"),
            "location": field(pin, "location"),
        }
    return pins


def describe(pin: dict[str, str] | None) -> str:
    if pin is None:
        return "-"
    what = pin["version"] or (f"branch {pin['branch']}" if pin["branch"] else "")
    revision = pin["revision"][:10]
    return f"{what} ({revision})" if what else revision


def same(a: dict[str, str], b: dict[str, str]) -> bool:
    return (a["version"], a["revision"], a["branch"]) == (b["version"], b["revision"], b["branch"])


def compare(root: dict[str, dict[str, str]], hydrangea: dict[str, dict[str, str]]):
    rows = []
    for identity in sorted(set(root) | set(hydrangea)):
        left, right = root.get(identity), hydrangea.get(identity)
        if left is None:
            kind = "hydra-only"
        elif right is None:
            kind = "root-only"
        elif not same(left, right):
            kind = "differs"
        else:
            continue
        rows.append({"package": identity, "kind": kind, "root": describe(left), "hydrangea": describe(right)})
    return rows


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--strict", action="store_true", help="exit 1 when any pin differs")
    parser.add_argument("--json", action="store_true", help="print the differences as JSON")
    parser.add_argument("--root", type=Path, default=REPO_ROOT / "Package.resolved")
    parser.add_argument("--hydrangea", type=Path, default=REPO_ROOT / "hydrangea" / "Package.resolved")
    args = parser.parse_args(argv)
    try:
        root = load_pins(args.root)
        hydrangea = load_pins(args.hydrangea)
    except (OSError, ValueError, KeyError, json.JSONDecodeError) as error:
        print(f"check-resolved-parity: cannot read the pins: {error}", file=sys.stderr)
        return 2
    rows = compare(root, hydrangea)
    if args.json:
        print(json.dumps({"root_pins": len(root), "hydrangea_pins": len(hydrangea), "differences": rows}, indent=2))
    else:
        width = max([len(row["package"]) for row in rows] + [7])
        print(f"{'package'.ljust(width)}  {'kind'.ljust(10)}  {'root Package.resolved'.ljust(36)}  hydrangea/Package.resolved")
        for row in rows:
            print(f"{row['package'].ljust(width)}  {row['kind'].ljust(10)}  {row['root'].ljust(36)}  {row['hydrangea']}")
        counts = {kind: sum(1 for row in rows if row["kind"] == kind) for kind in ("differs", "root-only", "hydra-only")}
        print(
            f"PARITY pins root={len(root)} hydrangea={len(hydrangea)} differing={len(rows)} "
            f"(differs={counts['differs']} root-only={counts['root-only']} hydra-only={counts['hydra-only']})"
        )
    drift = [row for row in rows if row["kind"] == "differs"]
    if args.strict and drift:
        print(f"FAIL parity (--strict): {len(drift)} pin(s) differ between the two Package.resolved files", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
