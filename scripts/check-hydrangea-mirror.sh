#!/usr/bin/env bash
#
# hydrangea/ is a hand-maintained mirror of the Hydrangea sources and tests that live in the
# monorepo's own targets: the same files, differing only in their `import` lines (the package
# splits NucleicCore into HydrangeaCore, HydrangeaNode, HydrangeaMesh, ...). Nothing generates it,
# so every fix has to be applied twice, and the 0.8.1 (996) fix touched thirteen file pairs.
#
# This check diffs each mirrored pair modulo import lines and fails on drift, so a fix that lands
# on one side only cannot merge. Known, pre-existing differences are allow-listed below by path;
# remove an entry once the pair is reconciled.
#
#   make check-mirror      # also runs as part of `make test`
set -euo pipefail
cd "$(dirname "$0")/.."

python3 - <<'PY'
import pathlib, re, sys

PAIRS = [
    # (monorepo dir, mirror dir, recursive)
    ("Sources/NucleicCore/Hydrangea", "hydrangea/Sources/HydrangeaCore", False),
    ("Sources/NucleicCore/Node", "hydrangea/Sources/HydrangeaNode", True),
    ("Tests/NucleicHydrangeaTests", "hydrangea/Tests/HydrangeaCoreTests", False),
    ("Tests/NucleicHydrangeaTests/Node", "hydrangea/Tests/HydrangeaNodeTests", False),
]
# Pre-existing differences, by mirror-relative path. Reconcile and delete, never extend casually.
ALLOWED_DRIFT = {
    "hydrangea/Tests/HydrangeaNodeTests/HydrangeaRebalanceTests.swift",
}
ALLOWED_MISSING_IN_MIRROR = {
    "hydrangea/Tests/HydrangeaCoreTests/SecretStoreTests.swift",
}
ALLOWED_EXTRA_IN_MIRROR = {
    "hydrangea/Tests/HydrangeaNodeTests/MacToMacPairingEndToEndTests.swift",
    # The SILGen-workaround helper is one file in the monorepo target and one per package target.
    "hydrangea/Tests/HydrangeaNodeTests/HydrangeaExpectations.swift",
    # Lives in the monorepo's Tests/NucleicCoreTests (not NucleicHydrangeaTests); the convergence
    # gate (tools/hydrangea-convergence/check.py) compares it against that twin byte-for-byte.
    "hydrangea/Tests/HydrangeaCoreTests/GitRunnerTimeoutTests.swift",
}
IMPORT = re.compile(r"^\s*(@testable\s+)?import\s")

def normalized(path):
    return [l for l in path.read_text().splitlines() if not IMPORT.match(l)]

problems = []
checked = 0
for src, dst, recursive in PAIRS:
    s, d = pathlib.Path(src), pathlib.Path(dst)
    files = sorted(s.rglob("*.swift") if recursive else s.glob("*.swift"))
    mirrored = sorted(d.rglob("*.swift") if recursive else d.glob("*.swift"))
    for f in files:
        m = d / f.relative_to(s)
        if not m.exists():
            if str(m) not in ALLOWED_MISSING_IN_MIRROR:
                problems.append(f"missing in mirror: {m}  (source {f})")
            continue
        checked += 1
        if normalized(f) != normalized(m) and str(m) not in ALLOWED_DRIFT:
            problems.append(f"drift: {f} != {m} (ignoring import lines)")
    for m in mirrored:
        f = s / m.relative_to(d)
        if not f.exists() and str(m) not in ALLOWED_EXTRA_IN_MIRROR:
            problems.append(f"extra in mirror: {m}  (no {f})")

if problems:
    print("hydrangea/ mirror drift:")
    for p in problems:
        print("  " + p)
    print(f"\n{len(problems)} problem(s) across {checked} mirrored file(s). "
          "Apply the change to both copies, or reconcile and update the allow-list in "
          "scripts/check-hydrangea-mirror.sh.")
    sys.exit(1)
print(f"hydrangea/ mirror in sync: {checked} file pair(s) match modulo import lines.")
PY
