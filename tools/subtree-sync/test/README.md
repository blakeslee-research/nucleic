# Subtree-sync integration harness

`harness.sh` is a destructive-by-design test only inside its own `mktemp`
directory. It creates a fake monorepo bare remote, a fake child bare remote,
working repositories, and a persistent scratch mirror. It never reads from or
writes to a configured Gitea instance.

Run it from any directory with Bash, Python 3.11+, Git, and `git-subtree`:

```bash
tools/subtree-sync/test/harness.sh
```

Use `--keep` to retain the temporary repositories and per-run logs after the
test. The retained directory is printed on stderr:

```bash
tools/subtree-sync/test/harness.sh --keep
```

The harness supplies its own enabled one-child projections file, sets
`NUCLEIC_SYNC_MIRROR` to the fixture mirror, sets
`NUCLEIC_SYNC_SKIP_SCAN=1`, and uses a curl-compatible `GITEA_API_STUB` that
records every request. A Git wrapper records pushes and provides deterministic
barriers for the crash and overlapping-run cases; it delegates every Git
operation to the real executable.

The output is TAP-like and covers all branch reconciliation cases requested by
the deployment rehearsal: first publication, steady-state no-ops,
monorepo-only export, idempotent child inbound PRs, merge-commit convergence,
squash detection, simultaneous monorepo/child work, crash healing,
optimistic-cache-lock contention, child force-push detection, deleted-cache
refusal, and export-only `main`. Tag propagation is reported as skipped because
`reconcile.sh` has no scriptable tag mode; the separate workflow owns it.

Do not point the harness variables at real repositories. Its fixtures include
intentional force pushes and ref deletion to verify fail-stop behavior.
