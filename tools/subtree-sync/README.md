# Subtree mirror operations

This directory owns the bidirectional, history-preserving projections from the
Nucleic monorepo into child repositories. The monorepo remains authoritative.
All projections in `projections.toml` are disabled initially, so merging these
files does not publish a child, create a PR, or update the heartbeat.

## Architecture

`reconcile.sh` is the only branch-sync implementation. It works from a
persistent bare `--mirror` clone named by `NUCLEIC_SYNC_MIRROR`; it never makes
an Actions checkout or reclones the 4.15 GiB pack for each run. Each enabled
child and each of `dev`/`main` has two durable monorepo refs:

- `refs/nucleic-sync/cache/<child>/<branch>` is the cache branch on which the
  source branch is merged and `git subtree split --rejoin` runs. `--rejoin`
  never runs on `dev` or `main` themselves.
- `refs/nucleic-sync/published/<child>/<branch>` is the child commit last known
  to have been published successfully.

These refs deliberately live outside `refs/heads/`. They stay out of developer
clones, `git branch`, and ordinary GitLab/GitHub push mirrors. Publishing the
updated cache ref without force is the optimistic-concurrency lock. Gitea's
workflow `concurrency` setting is only advisory: if another run wins the cache
push, the loser refetches and recomputes from the winning cache history.

For outbound work the split commit is `S`, the current child branch head is
`C`, and the published ref is `P`. Every child push is an ordinary
fast-forward. `main` is export-only. New work on child `dev` is imported on the
single bot-owned branch `sync/inbound/<child>`, which is rebuilt from current
monorepo `dev` and is the sole branch the automation may force-push. Its
worktree starts at the current cache commit: that commit has the same tree as
`dev` plus the `--rejoin` parent needed for a truly non-squashed subtree pull.
The PR therefore contains the join ancestry while presenting only the child
tree change against `dev`.

The reconciler never builds, tests, resolves dependencies, or executes scripts
from a projected tree. The `build_cmd` values in the TOML registry are operator
metadata for ordinary, unprivileged child/PR CI only. Public candidates are
scanned on every outbound push. `--pre-publish <child>` forces the same scan for
a private child. The scan repository is bare, contains only a ref to `S`, and
therefore exposes only the projected history to gitleaks and trufflehog. An
empty `scan_allowlist` means no exceptions; a nonempty value names an
owner-reviewed, repo-relative gitleaks config in the source commit.

After every successful reconcile run, including a fully-converged run that
publishes nothing, `refs/nucleic-sync/heartbeat` advances to an empty-tree
commit whose subject carries the UTC run timestamp and an `outcome=` summary
(`mutated` or `no-op`). It is exempt from the "no-op runs create nothing"
rule, whose intent is no child pushes, PRs, or cache/published-ref changes,
not liveness. Dry runs and runs with no enabled projections do not mutate it.

## Taxonomy notes

Owner-approved plan amendment (projections follow phased enablement):

- **`hydrashell`** — new public-candidate child (MIT, `hydrangea/shell/LICENSE`). Live prefix
  `hydrangea/shell/` needs no restructuring. Activates as Phase 2.5 immediately after
  `containerization`. Prerequisite: `nucleic-brush` must be public
  first so `hydrangea/shell/`'s Cargo git-deps on brush resolve from the child.
- **`hydrangeaos`** — public-candidate (MIT), projected from `hydrangea/os/`. `hydrangea/shell/` is not
  part of the hydrangeaOS projection; it projects separately as `hydrashell`.

## Reconciliation decisions

The `dev` table is evaluated in this order:

| Case | Ancestry/state | Outcome |
| --- | --- | --- |
| a | `C` absent and `P` absent | First publication: run outbound gates, push `S` to child `dev`, set `P=S`. |
| b | `C == S` | Converged, including crash recovery: heal `P=C`; do not push the child. |
| c | `C == P` and `P` is an ancestor of `S` | Monorepo-only change: run gates, fast-forward child to `S`, set `P=S`. |
| d | `C` is an ancestor of `S` | Child work is already represented upstream: run outbound scan when required, fast-forward child to `S`, set `P=S`. |
| e | `P` is an ancestor of `C` and `C != S` | New child work: rebuild/update the inbound branch and its PR; do not push the child. |
| f | Anything else | Fail-stop with refs retained: unrelated heads, a non-fast-forward, or child behind `P`. |

Child `main` accepts only cases a-c. Any child-only `main` commit is an explicit
error, even if a later graph happens to contain it. All remote state and child
pushes are non-force; no automated recovery rewrites shared history.

### MERGE-COMMIT-ONLY inbound rule

Every `sync/inbound/**` PR **must be merged with a merge commit**. Disable squash
and rebase merge methods for these PRs. Squash/rebase discards the second parent
and the git-subtree join trailers, so a subsequent split cannot prove that the
child commit is present and the projection becomes permanently wedged. The PR
body repeats this rule. The reconciler records `Nucleic-Child`,
`Nucleic-Prefix`, `Nucleic-Child-Head`, and `Nucleic-Source-Head` trailers and
emits `SQUASHED_INBOUND_DETECTED`, distinct from generic divergence, if a
closed/merged inbound loses that ancestry.

An open inbound PR is idempotent. The bot queries
`GET /api/v1/repos/<owner>/<repo>/pulls` by exact head/base, updates the existing
PR, and treats create/update HTTP 409 or 422 as already-existing races. For a
test harness, set `GITEA_API_STUB` to a curl-compatible executable; it is invoked
with the exact argument vector that would otherwise go to `curl`.

If `git subtree pull` conflicts, the reconciler does not resolve or commit it.
It prints the source SHA, child SHA, and unmerged paths, leaves the existing
remote inbound branch untouched, retains the scratch worktree named in the
diagnostic, and exits nonzero.

## Commands

The scheduled workflow normally runs every enabled projection. Operator forms:

```bash
tools/subtree-sync/reconcile.sh --child nucleic-edge
tools/subtree-sync/reconcile.sh --child nucleic-edge --source-ref refs/heads/dev --dry-run
tools/subtree-sync/reconcile.sh --pre-publish nucleic-edge --dry-run
```

`--source-ref` deliberately accepts only `dev` or `main` (including
`refs/heads/...` spellings), so a manual SHA cannot accidentally redefine a
published branch. A branch a projection declares but the monorepo does not
carry is skipped with a log line, not a fail-stop, so an unscheduled gap in the
branch set cannot wedge every other projection; if that branch already has
`cache`/`published` state the skip is logged as a `WARNING` and the state is
retained untouched. Naming the missing branch with `--source-ref` still fails
(`MISSING_REQUESTED_SOURCE_BRANCH`) so an explicit request never becomes a
silent no-op. `subtree-tags.yml` applies the same fallback when it reads this
registry: it prefers `main` and drops to `dev` only when `main` is absent. Its
child-side gate is deliberately not relaxed — a release tag still requires the
split to be present on the child's `main`, so a child whose `main` was never
published cannot be tagged until that branch exists on both sides. `--pre-publish` selects that child and forces gitleaks plus
trufflehog for every selected branch; it still obeys `enabled=false` and is a
complete no-op for a disabled projection. Set `NUCLEIC_SYNC_SKIP_SCAN=1` only in
the isolated test harness.

Child URLs default to
`<GITEA_SSH_USER>@<GITEA_SSH_HOST>:<OWNER>/<child>.git`. Production uses the
internal `ssh://git@gitea:22/<owner>/<repo>.git` endpoint. A common
`NUCLEIC_CHILD_REMOTE_BASE` or a per-child
`NUCLEIC_SYNC_CHILD_URL_<UPPER_SNAKE_CHILD>` can override that. The secret names
are read from the registry and resolved indirectly from the environment. SSH
always uses `BatchMode`, `IdentitiesOnly`, strict host checking, and the pinned
`GITEA_SSH_KNOWN_HOSTS` value or `GITEA_SSH_KNOWN_HOSTS_FILE`.
Production API requests use the internal `http://gitea:3000` endpoint.
For generic runners, set the non-secret organization or repository Actions variable
`RUNNERS_SSH_KNOWN_HOSTS` to
`gitea ssh-ed25519 <base64-public-host-key>`; the
dedicated runner may instead provision that entry in `/etc/ssh/ssh_known_hosts`.

## Runbooks

### Squashed inbound recovery

1. Disable the projection and freeze writes to both monorepo `dev` and child
   `dev`. Do not delete or rewrite any `refs/nucleic-sync/**` ref.
2. Record the diagnostic's source SHA, split SHA, and `Nucleic-Child-Head`.
   Archive the old inbound branch and the offending PR/merge method.
3. Prefer reverting the squash/rebase commit, then rebuild
   `sync/inbound/<child>` from the pre-merge source with a non-squashed
   `git subtree pull` of the recorded child head. Merge that PR with a merge
   commit. If the squashed tree must remain, an owner must construct an
   equivalent join-aware subtree merge on a private repair branch; do not add
   trailers to a one-parent squash and call it repaired.
4. In an isolated mirror, split the repaired `dev` through the retained cache.
   Require the recorded child head to be an ancestor of the new `S` and require
   `S^{tree}` to equal the expected child tree.
5. Run two dry/no-op reconciliation cycles with identical `S`, `C`, and `P`,
   then re-enable. Preserve the incident refs until a later maintenance window.

### Cache-ref loss / re-baseline

If `P` exists but its cache ref does not, the script emits
`DELETED_CACHE_REF`; it never initializes from the source branch. A fresh split
of a different graph can produce an unrelated `S` even when the files match.

1. Disable the projection; freeze monorepo and child writes. Record source,
   child, and published SHAs, and back up all remaining sync refs plus their
   reachable objects.
2. In a private mirror/worktree at the source branch, run a rehearsal split
   using the last published child commit as the graft point, for example
   `git subtree split --prefix=<prefix> --onto=<P> --rejoin`. Never do this on
   `dev`/`main` themselves.
3. Require `P` to be an ancestor of candidate `S`; require `S^{tree}` to equal
   both the expected prefix tree and the intended child tree. If either check
   fails, stop and reconstruct missing inbound ancestry first.
4. Owner-review the evidence, then create the missing cache ref with one
   ordinary (non-force) push of the rehearsal cache HEAD. Do not move `P`.
5. Run two no-op cycles, unfreeze, and re-enable only after both converge.

### Prefix migration

Use this sequence without shortcuts:

1. **Freeze** writes in both repositories.
2. **Import pending** child `dev` work at the old prefix and merge it with a
   merge commit.
3. **Disable** the projection.
4. Land the **git mv PR** that changes the prefix, updating the TOML registry
   and workflow path in that same PR.
5. In a **private rehearsal**, build the new cache/split with `--onto=<P>`; do
   not publish rehearsal refs.
6. Require the candidate split to be a **descendant** of `P` and require its
   tree to match the exact expected new-prefix/child tree.
7. Install the reviewed cache state and require **two no-op cycles** with stable
   SHAs.
8. **Re-enable** and unfreeze.

### Force-push policy

Automation never force-pushes a child branch, sync state ref, tag, source
branch, or heartbeat. The only exception is the bot-owned, unshared
`sync/inbound/<child>` branch, updated with `--force-with-lease` so one stable PR
can follow current `dev`.

Any other force push requires explicit owner approval, a scheduled maintenance
window, frozen writes, backups of every affected ref/object, exact old/new SHA
documentation, and post-change ancestry/tree verification. It is never an
incident-response shortcut and must not be added to `reconcile.sh`.

## Bot account checklist

- Create one dedicated `nucleic-subtree-sync-bot`; never reuse a human identity.
- Add it as a collaborator only on the Nucleic monorepo and the projected child
  repositories. Grant no organization-wide access.
- Generate one SSH key for Git transport and one PAT with only
  `write:repository` (and the minimal API rights Gitea requires to create/update
  monorepo PRs).
- Store them only as the monorepo Actions secrets
  `NUCLEIC_SUBTREE_SYNC_BOT_SSH_KEY` and `NUCLEIC_SUBTREE_SYNC_BOT_PAT`. Do not
  add them to child-repository secrets or runner images. The per-projection
  `ssh_key_secret` and `pat_secret` settings remain supported as a local/test
  compatibility fallback.
- Pin the Gitea SSH host key in the isolated runner's
  `/etc/ssh/ssh_known_hosts` (or provide the pinned value); never use
  `StrictHostKeyChecking=no` or runtime `ssh-keyscan` trust-on-first-use.
- Confirm the bot cannot read or write unrelated repositories, then test with a
  dry run before enabling its projection.

### CI-2 package, registry, and runner admin (hydrashell / hydrangeaos)

Beyond the per-child sync bots above, the hydrashell/hydrangeaos public-candidate path
needs these org-level CI-2 items before enablement:

- Dedicated CI bot user with a `write:package` PAT, stored as the org secrets
  `BR_PACKAGES_TOKEN` and `BR_PACKAGES_USER`.
- `GHCR_USER` / `GHCR_TOKEN` for the primary hydrangeaos image pushes to GHCR.
- Register a `linux-arm64` act_runner that is privileged and buildx-capable
  for rootfs jobs.
- Registry decision: the owner confirmed Cloudflare's ~100 MB request-body cap,
  and this residential-IP instance cannot be grey-clouded. Container images stay
  GHCR-primary; Gitea package registries are limited to sub-100 MB artifacts:
  debs, the kernel, and the hydrashell binary.

### CI-3 rootfs producer constraint

The container `defaultImage` stays on `ghcr.io`; no Gitea repoint or ContainerEngine
authentication change is needed for container pulls. CI-3 is limited to repointing the
Linux-rootfs default, `defaultLinuxRootfsImage`, from the existing GHCR `:26.07` artifact
to the R2 HTTPS URL, plus the matching test-string updates. That change **must** land
before the next `os/VERSION` bump because `hydrangeaos-vm` and `hydrangeaos-vm-desktop` rootfs
artifacts are no longer OCI-published anywhere.

## Runner and monitoring checklist

The `nucleic-sync` runner is isolated and dedicated to this job. It needs:

- Git with the `git-subtree` contrib command installed;
- a persistent volume for `/var/lib/nucleic-sync/nucleic.git`, sized for the
  monorepo mirror, subtree histories, and maintenance headroom;
- Python 3.11+ for TOML/JSON parsing, plus pinned gitleaks and trufflehog
  binaries;
- a pinned Gitea SSH host key and no broadly scoped ambient credentials; and
- egress only to the expected Gitea SSH/API endpoints.

It must never execute projected code. Public-child pull-request CI belongs on a
different, secret-free, unprivileged runner pool. That pool may use the
informational `build_cmd`; the sync runner may not.

Monitor `refs/nucleic-sync/heartbeat` from outside the Actions runner. Read its
tip subject and commit time with `git ls-remote` plus a minimal object fetch.
Because the heartbeat advances on every successful run, mutating or not,
freshness alone is a valid liveness signal: a stale heartbeat means the cron
stopped running, not that it had nothing to do. While at least one projection
is enabled, alert once the heartbeat is older than N scheduled intervals — two
missed windows (the workflow runs at minutes 17 and 47) is a reasonable N —
and page after 90 minutes. Also alert immediately on a failed workflow, a
heartbeat that moves backward, or a ref that becomes non-commit. Suppress
stale-heartbeat alerts while every projection is disabled or during a
documented maintenance freeze; the inert configuration intentionally emits no
heartbeat.

## Release tags

`.gitea/workflows/subtree-tags.yml` is separate because branch/tag filters and
path filters interact poorly in a shared push trigger. A monorepo tag named
`<child>/v<version>` is eligible only when that child is enabled. The job splits
the tagged commit without `--rejoin`, verifies that split is an ancestor of
child `main`, and creates annotated child tag `v<version>` at the split. The
annotation records the source tag and monorepo SHA. Existing conflicting tags
fail-stop and are never rewritten. Tags without the child prefix are root app
tags and never propagate.
