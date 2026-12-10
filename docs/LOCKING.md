# Nucleic — File Locks & Parent-Scoped Worktrees (v0)

A dedicated, explicit file-lock system for parallel sessions, scoped to each session's
**parent worktree/branch**, with all-or-nothing acquisition, a fair waiter queue, and a
release that fires on *merge-into-parent* no matter who performed the merge.

This replaces the current **implicit** lock — where a session's "lock" is an emergent
property of a live `git diff` (`AppStore.gatherActiveWork` over `SessionController.unmergedFiles`)
— with authoritative records owned by a `LockManager` actor. It also introduces **nested
worktrees** (a session whose parent is another session) and the cascade behavior that keeps
the tree consistent as work lands upward.

**Status:** shipped; doc updated 2026-08-07. The system is live — the actor is
`HydrangeaLockManager` (`Sources/NucleicCore/Hydrangea/HydrangeaLockManager.swift:119`) and the parent
pointer landed as migration `v14-parent-refs`. Amends WORKTREE_MANAGER §1 (adds a parent
pointer; "one session ↔ one worktree ↔ one branch" still holds) and §4. (Lock state itself is
*not* a SQLite table: it lives in Hydrangea's replicated per-domain lock ledger — see the
amendment below — so the "two new tables" this line once promised RUNTIME §4 never landed;
`v14-parent-refs` added the parent columns to `session` instead.) Git commands
are spelled out so the plumbing is reviewable; the Swift surface (§7) is the stable contract.

> **Amended 2026-07-21 — the locking system moves into Hydrangea and becomes mesh-wide.** See
> [HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md) §17. Everything in this doc — acquisition, the
> queue, grant/re-ground, cascade, landing detection — **remains normative**; what changes is
> where the state lives (a replicated per-domain **lock ledger**), the actor's home
> (`HydrangeaLockManager` in `Sources/NucleicCore/Hydrangea/`, run by the domain's **lock
> authority**), and release visibility: release is **fenced on Hydrangea propagation** — no
> device observes a lock as released until it holds the landed project files via Hydrangea
> (HYDRANGEA_SHARDING §17.4). Hydrangea is the natural home for
> locks, and Hydrangea is now a **mandatory feature**, so the move carries no
> on/off-state concerns.

---

## 0. Problem & motivation

### 0.1 The leak

Sessions whose **agent** performs the merge itself (`git merge` from its own shell, outside
the app's autoship `MergeQueue`) frequently never release their file locks. Autoship sessions
*usually* release, but inconsistently. The result: a stale lock blocks other agents
indefinitely until someone hits the manual "Release File Locks" button.

### 0.2 Root cause — there is no real lock

Today a "lock" is inferred, not held. `SessionController.unmergedFiles(into:)` computes
"files this session changed that aren't yet in `target`," and `gatherActiveWork` treats that
set as the session's held locks. A file is "locked" only while that diff keeps reporting it.
Release happens two ways, **both brittle**:

1. **Explicit suppression** — `AppStore.forceReleaseLocks` inserts the session into a
   `forciblyReleased` set. Wired into exactly one place: the `.merged` case of
   `handleShipUpdate` (autoship only).
2. **Natural emptying** — the `target...HEAD` three-dot diff goes empty when the work lands.

The leak follows from three compounding facts:

| # | Fact | Consequence |
| --- | --- | --- |
| 1 | The agent process has a shell and can `git merge` itself | Agent-driven merges never call `forceReleaseLocks` — release depends *entirely* on the diff emptying |
| 2 | Merge target + lock computation are **hardcoded to `project.defaultBranch`** (`SessionController.integrate`, `unmergedFiles`, `shipIfCompleted`) | Work that lands in a *different* parent never empties the diff against `defaultBranch`; and **every session shares one lock namespace**, so "separate parents" don't actually isolate |
| 3 | `unmergedFiles` unconditionally unions in untracked files + `git diff HEAD` | A stray untracked/dirty file keeps the footprint non-empty → lock pinned forever |

### 0.3 Design decisions (from review, 2026-06-15)

| Question | Decision |
| --- | --- |
| Lock domain (file mutual-exclusion scope)? | **Per root tree** (resolved 2026-06-15, reversing per-immediate-parent). Mutual exclusion spans every session whose lineage flows to the same top-level project branch (`rootRef`) — parent↔child, siblings, cousins all contend; different top-level branches don't. |
| Release target / parent pointer? | **Immediate parent.** A session releases when its work lands in its own `parentRef` (a project branch, or a parent session's branch for a nested child). Cascade re-targets `parentRef`; `rootRef` is invariant. |
| Do worktree-less sessions lock? | **Yes** (resolved 2026-06-15). A session editing a branch checkout directly still acquires/holds locks; for it, "landed in parent" = committed to its branch. |
| How is release triggered when the agent merges itself? | **Both** — release immediately when Nucleic mediates the merge, *and* a git-ancestry poll backstop that detects agent/user merges, keyed on landed content so dirty residue can't pin a lock. |
| Mid-work the agent needs a new, contended file. Hold or release? | **Hold edited, queue for delta** — keep locks on files already held, queue only for the new file. All-or-nothing is strict at *initial* acquisition. |
| On grant, how is the worktree updated, and what on conflict? | **Merge parent in; pause on conflict** — `git merge <parent>` into the session branch; on conflict keep the lock held and surface a paused/conflict state. |
| When a parent merges up / is removed, what happens to its children? | **Re-target to grandparent** — rewrite the child's parent to the grandparent; the child updates against the new parent on its next grant. |
| Build scope | **Full nested end-to-end** — plumbing *and* the create-child flow, tree view, cascade UX, orphan handling, iOS parity. |

---

## 1. Invariants

1. **Locks are authoritative and explicit.** A lock is a record in the `LockManager`, not a
   value derived from a live `git diff`. The diff is used only to *detect* release (§4.4), and
   only over the specific locked files.
2. **A lock is scoped to the root tree.** `domain = rootRef` — the top-level project branch
   the session's lineage flows to. Every session in that tree (parent, child, sibling, cousin)
   contends for a file: at most one may hold/edit it at once — if a file is being edited it is
   locked. Two sessions under *different* top-level branches never contend. A session still
   *releases* against its own immediate `parentRef` (§4.4).
3. **All-or-nothing at acquisition.** A session with no locks yet acquires its full requested
   set atomically or nothing — it never holds a subset while blocked. (Mid-work expansion is
   the one bounded exception, §4.2.)
4. **Release only on merge-into-parent.** A lock releases when its file's content has landed
   in the parent (mediated or detected), or on explicit/lifecycle release — **never on a bare
   commit** inside the worktree.
5. **One session ↔ one worktree ↔ one branch ↔ one parent.** Extends WORKTREE_MANAGER §1 with
   an explicit parent pointer. The parent may be a project branch or another session's branch.
6. **Survivable.** Lock records and waiter queues persist (§6) and are reconciled against
   `git` + session state on launch; a crash never strands a lock or silently reorders a queue.
7. **Fail toward progress, not deadlock.** A blocked next-up waiter yields its place (§4.3); a
   gone/terminal holder or waiter is reaped; granting is gated by *readiness*, never by a stuck
   predecessor.
8. **Mesh-consistent release (2026-07-21).** A release is *published* once — by the domain's
   lock authority, when the work has landed — but *observed* per device: a device treats a
   lock as released only when it holds the landed project files via Hydrangea (manifests +
   shards, packs applied — HYDRANGEA_SHARDING §17.4). The landing host observes its own release
   immediately; a device that lacks the content keeps seeing the lock held. Never fail open.

---

## 2. Domain model

### 2.1 Lock domains and the worktree tree

A **lock domain** is identified by a session's **root ref** — the top-level project branch its
whole lineage flows to. Every session in one tree shares that single domain, so file
mutual-exclusion spans the entire tree (parent, child, sibling, cousin). A session's *release*
target is its own immediate `parentRef` (which varies per node); the *lock domain* is the
shared `rootRef` (invariant under cascade).

```
project branch: dev ═══════════════════════ LOCK DOMAIN "dev"  (rootRef for the whole tree)
   ├── session Q   parentRef=dev        rootRef=dev
   └── session P   parentRef=dev        rootRef=dev
         └── branch nucleic/P
               ├── child C1  parentRef=nucleic/P   rootRef=dev
               └── child C2  parentRef=nucleic/P   rootRef=dev

• One domain "dev":  Q, P, C1, C2 all contend on a file — only one may edit it at a time
• Parent/child:      P and C1 DO contend (same tree); holder edits, the other waits (§2.2, §4.5)
• Release target:    each clears its lock when its file lands in its own parentRef
                     (P→dev, C1/C2→nucleic/P) — though the lock domain is the shared root "dev"
• Cascade:           P merges into dev & is removed ⇒ C1,C2 re-target parentRef "nucleic/P"→"dev";
                     rootRef "dev" never changes (§5.2)
```

| Term | Meaning |
| --- | --- |
| **Parent ref** | The branch a session merges into / **releases against** (also its update-on-grant source). Project branch for a top-level session; parent session's branch for a child. Cascade rewrites it (§5.2). |
| **Root ref** | The top-level project branch a lineage flows to. The **lock-domain key**. Invariant under cascade. |
| **Lock domain** | All locks + the waiter queue for one `rootRef`. The unit of isolation: one tree = one domain. |
| **Member** | Any session in the tree (its `rootRef` matches). **All** members contend on a file. |
| **Holder** | The session that currently owns a lock on a given `(domain, path)`. |
| **Waiter** | A session suspended in a domain's queue until it can acquire its delta. |
| **Delta** | The contended files a mid-work session is still waiting on (it already holds the rest). |

### 2.2 The whole tree contends; parent/child don't deadlock

**No two sessions in a tree may edit the same file at once** — if a file is being edited it is
locked, period. So `P` and its child `C1` both wanting `auth.swift` contend: whoever holds it
edits, the other waits. This is broader than sibling-only coordination, and it is the explicit
requirement.

The earlier worry was a parent/child *deadlock* — "P can't release until it merges up; C1
can't proceed until P releases." It doesn't occur, because the holder's progress never depends
on the waiter:

- `P` holds `auth.swift` and releases it when `auth.swift` lands in **P's** parent (`dev`) —
  i.e. when P ships. P's ability to ship never depends on C1.
- Once P ships, P is removed and C1 **re-targets** to `dev` (§5.2); the lock releases, C1 is
  granted, updates its worktree (now merging `dev`, which carries P's change), and proceeds.

So the holder always makes independent progress, the waiter is always eventually granted, and
at no instant are both editing the file. Cross-subtree divergence (cousins editing a file in
turn from different bases) is still possible and resolves where it belongs — at the merge into
the shared root — by the existing conflict flow, **not** by allowing simultaneous edits.

---

## 3. The parent pointer (data-model change)

### 3.1 `Session` gains three fields

`Session` (`Sources/NucleicCore/Session.swift`) currently stores its own `branch` and the
fork commit `baseSHA`, but **never the parent branch**. Add:

```swift
/// The branch this session merges into and **releases its locks against** — its release
/// target + update-on-grant source (LOCKING §4.4–4.5). A project branch (e.g. "dev") for a
/// top-level session, or a parent session's branch ("nucleic/<slug>") for a nested child.
/// Cascade rewrites this to the grandparent (§5.2). For a worktree-less session it is the
/// branch it edits — "landing in the parent" means committing to that branch.
public var parentRef: String?

/// The top-level project branch this session's lineage flows to — its **lock domain**
/// (LOCKING §2). All sessions sharing a `rootRef` contend on files; different roots don't.
/// Invariant under cascade (a child re-targets `parentRef`, never `rootRef`).
public var rootRef: String?

/// Set when `parentRef` is another session's branch — the parent session's id. Drives the
/// dependency tree and cascade (LOCKING §5). nil when the parent is a project branch.
public var parentSessionID: SessionID?
```

### 3.2 `createSession` records the parent

In `AppStore.createSession` the base is already resolved
(`let resolvedBase = base ?? project.defaultBranch`). Record it as the parent, and detect a
session parent:

```swift
let parent = liveSession(whoseBranchIs: resolvedBase.value)   // a live session ⇒ nested child
let session = Session(
    …,
    branch: worktree?.branch ?? resolvedBase.value,
    baseSHA: worktree?.baseSHA,
    parentRef: resolvedBase.value,                    // release target (worktree-less: its own branch)
    rootRef:  parent?.rootRef ?? resolvedBase.value,  // inherit the tree's root, else this base IS the root
    parentSessionID: parent?.id,
    …)
```

*(The detection scan is illustrative; the implementation resolves it without an actor-hop per
controller — e.g. a `branch → SessionID` index maintained alongside `controllers`.)*

### 3.3 Repoint merge / unmerged / autoship targets to the parent

Three call sites are hardcoded to `project.defaultBranch` and must use the session's
`parentRef` (falling back to `defaultBranch` only for legacy rows where it's unset):

| Call site | Today | Change |
| --- | --- | --- |
| `SessionController.integrate` | `into: project.defaultBranch` | `into: GitRef(parentRef) ?? project.defaultBranch` |
| `SessionController.unmergedFiles` | `into: project.defaultBranch` | same |
| `AppStore.shipIfCompleted` (autoship enqueue) | `target: project.defaultBranch` | `target: parentRef ?? project.defaultBranch` |
| `AppStore.shipTargetLabel` (note text) | `project.defaultBranch.value` | `parentRef ?? …` |

This repoint fixes the release half of root-cause #2 (§0.2): merge/release now point at each
session's real `parentRef`, not a shared default. The *lock-domain* half is handled separately —
mutual exclusion is keyed by `rootRef` (§2, §4), so independent trees don't interfere while
everything within a tree does.

### 3.4 Worktree-less sessions participate

A session created with `useWorktree: false` edits a branch checkout directly (no isolated
worktree). It **still acquires and holds locks** — if a file is being edited it must be locked,
worktree or not. Its `parentRef` and `rootRef` are the branch it edits (e.g. `dev`), so it joins
that tree's lock domain and contends with every other session there. Because its working copy
*is* the branch, "landed in the parent" collapses to "committed to the branch": its lock on a
file releases once that file is committed (the `landed` check, §4.4, naturally sees the working
tree match `HEAD`). Invariant 4 (release-on-merge-not-commit) governs worktree sessions whose
branch is distinct from the parent; for a worktree-less session the branch *is* the parent, so a
commit is the landing.

### 3.5 Migration `v14-parent-refs`

```sql
ALTER TABLE session ADD COLUMN parent_ref TEXT;
ALTER TABLE session ADD COLUMN root_ref TEXT;
ALTER TABLE session ADD COLUMN parent_session_id TEXT;
```

A one-time backfill sets both refs for existing worktree sessions to `project.default_branch`
(they were all top-level under one branch), so they immediately share that root's lock domain and
show a parent. A nil `parentRef`/`rootRef` falls back to `defaultBranch` at read time for safety.
`SessionRow` / `SessionRow.toSession()` (`Persistence/GRDBMetadataStore.swift`) gain the three
columns.

---

## 4. `LockManager` — the dedicated system

A new `actor LockManager` (`Sources/NucleicCore/LockManager.swift`) owns all lock state.
*(2026-07-21: the actor relocates to `Sources/NucleicCore/Hydrangea/HydrangeaLockManager.swift` and
runs on the domain's lock authority — HYDRANGEA_SHARDING §17.3/§17.7. Its state is backed by the
replicated lock ledger; every semantic in this section is unchanged.)*
*(2026-08-15, as-built: that relocation is done, so the opening sentence above is stale as written —
`Sources/NucleicCore/LockManager.swift` no longer exists. The actor is `HydrangeaLockManager`, at
`Sources/NucleicCore/Hydrangea/HydrangeaLockManager.swift:119` (SDK twin
`hydrangea/Sources/HydrangeaCore/HydrangeaLockManager.swift:119`). Elsewhere in this doc
`LockManager` names the *role*, not the Swift type — see §7.)* It is decoupled from
git/session internals via **injected collaborators** (the same pattern as
`MergeQueue.setIntegrator`), so it is unit-testable with fakes:

```swift
public actor LockManager {
    /// Resolve a session's lock context (worktree path, parentRef, and rootRef = lock domain).
    var context: (@Sendable (SessionID) async -> LockContext?)?
    /// Update-on-grant: `git merge <parentRef>` into the session's worktree (LOCKING §4.5).
    var updateWorktree: (@Sendable (SessionID) async -> UpdateResult)?
    /// Release detector (batched): which of `paths` have landed in the session's parent? (§4.4)
    var landed: (@Sendable (_ session: SessionID, _ paths: [String]) async -> Set<String>)?
}

public struct LockContext: Sendable { let worktree: String; let branch: String; let domain: LockDomain }
public struct LockDomain: Hashable, Sendable { let ref: String }   // value = parent branch ref
public enum UpdateResult: Sendable { case clean; case conflicted([String]); case failed(String) }
public enum AcquireOutcome: Sendable { case granted; case cancelled }
```

*(**Correction**, 2026-08-15: the `// value = parent branch ref` comment on `LockDomain` above is
wrong. The domain key is the §2 `rootRef` — invariant 2 (§1) and `HYDRANGEA_SHARDING` §17.2 both key
the domain on `rootRef` for worktree projects (the trunk branch for nvrsion projects). The parent
ref is the **release target** (§4.4), not the domain. Building a lock context from this sketch
mis-keys the domain and breaks cross-session contention within one tree. `AcquireOutcome`'s two
cases here are likewise superseded — see the note under §7.)*

### 4.1 State

```swift
// Authoritative, persisted (LOCKING §6).
private var held: [LockKey: LockRecord]               // (domain, path) → holder
private var queues: [LockDomain: [Waiter]]            // ordered, FIFO with demotion
private var heldBySession: [SessionID: Set<LockKey>]  // reverse index for fast release

struct LockKey: Hashable { let domain: LockDomain; let path: String }
struct LockRecord: Sendable { let holder: SessionID; let acquiredAt: Date }
struct Waiter {                                       // continuation is transient (not persisted)
    let session: SessionID; let domain: LockDomain
    var delta: Set<String>; let enqueuedAt: Date
    let continuation: CheckedContinuation<AcquireOutcome, Never>
}
```

### 4.2 Acquisition — all-or-nothing, hold-edited-queue-for-delta

```
acquire(S, files):
    D       = context(S).domain
    paths   = normalize(files)                       // ConflictDetector.normalize / pathsOverlap
    mine    = paths ∩ heldBySession[S]               // already held — no-op
    needed  = paths − mine
    blocked = { p ∈ needed : held[(D,p)].holder ∉ {nil, S} }

    if blocked is empty:
        for p in needed: held[(D,p)] = (S, now)      // grant the whole delta
        return grant(S)                              // → §4.5 update-on-grant, then resume .granted

    else:                                            # something is contended
        if heldBySession[S] is empty:                # FRESH acquisition → strict all-or-nothing
            enqueue Waiter(S, D, delta: needed)      # take NOTHING; hold no locks while blocked
        else:                                        # MID-WORK expansion → hold edited, queue delta
            enqueue Waiter(S, D, delta: blocked)     # keep `mine`; queue only the contended files
        suspend on continuation                      # resumed by poll() (§4.3) when delta frees
```

Two properties this guarantees:

- **No "hold A while blocked on B" at first acquisition** (invariant 3). A fresh session takes
  zero locks until its *entire* set is free.
- **Mid-work never loses committed progress.** Once a session holds locks (has started
  editing), a newly-needed contended file only *queues* — the session keeps what it has. This
  is the bounded exception the user chose, and it can't reintroduce the fresh-acquisition
  deadlock because the held set is monotonic and already "earned."

Overlap uses the existing `ConflictDetector.pathsOverlap` (component-wise, so `src` ≠
`src2/x`) and `normalize` (`Sources/NucleicCore/Conflict.swift`), preserving directory-prefix
semantics. Intent-only overlap (no files given) is handled as today, surfaced as a soft prompt
rather than a hard lock.

### 4.3 Queue & demotion

`poll(D)` runs whenever a lock in `D` releases and on a low-frequency timer backstop:

```
poll(D):
    reservedBySession = {}                           # same-owner re-entrant grants may overlap
    for w in queues[D]  (in order):
        reservedByOthers = ⋃ { paths : (owner, paths) ∈ reservedBySession, owner ≠ w.session }
        free = { p ∈ w.delta : held[(D,p)].holder ∈ {nil, w.session}
                                  and p overlaps nothing in reservedByOthers }
        if free == w.delta:                          # readiness, not position, gates the grant
            for p in w.delta: held[(D,p)] = (w.session, now)
            reservedBySession[w.session] ∪= w.delta
            remove w; grant(w.session)               # → §4.5, resume .granted
        else if w is the head and still blocked:
            rotate w back one place                  # "demote by a place" (user's rule)
    reap any waiter whose session is terminal/gone → resume .cancelled
```

- **"Demote by a place."** A next-up waiter that can't get its whole delta moves back one slot
  so the following waiter becomes next-up. Over successive passes a perpetually-blocked head
  keeps yielding.
- **No starvation.** Because a grant is gated by *readiness* (its delta is free) and not by
  queue position, a ready waiter behind a blocked one is granted in the same pass. Demotion
  exists to keep FIFO fairness *among waiters competing for the same contended file* from
  degrading into a stuck head — it is not the thing that prevents starvation; readiness is.
- **Per-pass reservation** (`reserved`) stops two waiters from both being granted the same file
  in one pass — the analog of today's `aheadFootprints`.

The poll timer replaces today's 2-second `waiterPollInterval`; with release now event-driven
(a release calls `poll(D)` directly), the timer is only a crash/skew backstop and can be
slower (e.g. 5 s).

### 4.4 Release — mediated + interceptor event + git-ancestry poll

> **Scope (2026-06-17): locking applies ONLY to Nucleic Control projects.** `AppStore.lockDomain`
> returns `nil` for any non-control project, so its sessions never acquire a lock (`arbitrate`
> fails open) and none are reconstructed at launch. Rationale: a lock must release when its work
> *lands* (a `git merge`), and the only place Nucleic observes that merge **with certainty** is
> inside the control container, via the `git` interceptor shim ([[git-event]] / RUNTIME). Outside
> it we could not reliably unlock, so we don't lock at all rather than strand files.

> **Orchestra (2026-08-05, §11.1).** Everything below is evaluated for the **holder**, which for
> an Orchestra fan-out is the supervisor, not the worker that made the edit — the workers write
> into the supervisor's worktree, so it is the supervisor's divergence from `parentRef` that
> answers "has this landed?". Lifecycle release gains one fail-closed guard: a supervisor with
> live worker run tasks releases nothing, even though its own turn has ended.

A lock releases when its file's work has **landed in the parent**, by any path:

1. **Mediated (immediate).** When Nucleic performs the merge, release on success. In
   `AppStore.handleShipUpdate` the `.merged` case calls `lockManager.releaseAll(session)`
   instead of `forceReleaseLocks` — **after** `integrate` returns `.clean` (so a lock is never
   released before the merge fully completes). A future Nucleic-initiated manual merge does the
   same.
1b. **Interceptor event (immediate, certain).** When the in-container `git` shim reports a
   successful landing-capable op (merge/rebase/reset/commit/cherry-pick/revert/restore),
   `AppStore.observeGitOp` kicks `reconcileLocks` *immediately* — the agent's own `git merge`
   lands its work without Nucleic mediating, and the shim is the certain signal the poll only
   approximated. Reconcile is still content-verified (below), so the event is purely a fast-path
   trigger — only files that actually match the parent release. An agent-performed merge that
   fully lands an autoship session's work is also recorded as a ship (`markShippedIfLanded`).
2. **Detected (backstop poll).** For each holder `S`, the poll asks `landed(S, paths)` once over
   all of S's held paths (batched):

   ```
   landed(S, paths)  ≡  `git diff --name-only <S.parentRef> -- A B C`  in S.worktree → the
                        complement (paths it does NOT list) have landed   # one process per holder
   ```

   **Content equality is necessary but NOT sufficient (2026-07-27).** "The worktree matches the
   parent" is *also* how a worktree looks after `git reset --hard`, `git restore`,
   `git checkout <parent> -- <path>` or `git stash` — the work was discarded or parked, the parent
   never moved, and nothing landed. Releasing there frees a file the agent may `stash pop` straight
   back onto. So a landing additionally requires **the parent to have moved**: when a path is first
   observed diverging while held, `materializedLockWork` records the parent-side blob sha for it,
   and release requires that sha to have *changed*. Merge, squash and rebase all move it; a
   discard/park does not. The two consumers bias differently on the leftover case (settled, but the
   parent never moved): the **poll holds** it — mid-turn a park is routinely popped back — while the
   **turn-end sweep reaps** it, since the turn is over and a discarded edit shouldn't pin a file.

   **Never act on a tree mid-operation (2026-07-27).** A rebase/merge/cherry-pick/revert in flight
   checks the target out before replaying, so mid-operation *every* path the session changed
   transiently matches the parent — a snapshot that would dump the holder's whole lock set on state
   about to be undone. Both consumers skip a worktree with `rebase-merge`/`rebase-apply`/
   `MERGE_HEAD`/`CHERRY_PICK_HEAD`/`REVERT_HEAD` present and retry once it settles.

   Given those two rules, the check is **per-file and content-based**, which is why it is robust
   where the old footprint was not:
   - Works for **merge, squash, and rebase** (content lands regardless of commit ancestry).
   - Detects **agent-performed and user-performed merges** — the core leak — because it never
     depended on `forceReleaseLocks` firing.
   - **Untracked/dirty residue can't pin it:** only the locked `path` is checked, so a stray
     untracked file elsewhere is irrelevant (root-cause #3, §0.2).
   - A **bare commit** that hasn't merged still differs from the parent ⇒ lock retained
     (invariant 4) — *except* a worktree-less session, whose branch **is** the parent, so its
     commit is the landing and releases the lock (§3.4).

   *Active* uncommitted edits to a locked file also still differ from the parent ⇒ the session
   legitimately keeps holding its own in-flight file (this is "active work," not "residue").

   **Held paths and git paths are matched by OVERLAP, not equality (2026-07-27).** Acquisition
   already blocks siblings with `ConflictDetector.pathsOverlap` (directory-aware), but release
   compared held paths to `git --name-only` output by exact string, and the two speak different
   vocabularies:

   - A held path may be a **directory** — and git never
     emits a directory, so an area lock was always classified as nothing-to-protect and freed
     while files under it were unmerged.
   - Git reports a **submodule** as its gitlink (`sub`), never `sub/foo.txt`, so a lock on a file
     inside one never matched either.

   Both directions are fixed by asking "does any unmerged path overlap this held path?".
   `pathsOverlap` is componentwise, so `src` still never matches `src2/x`. A directory's
   parent-side blob resolves to its **tree** sha, which moves when anything beneath it moves — so
   the §4.4.2 parent-moved test works unchanged for areas.

   The footprint diffs also run **`--no-renames`** (`GitWorktreeManager.unmergedFiles`): with
   detection on, `--name-only` prints only a rename's *destination*, so a session that edited
   `Old.swift` and then `git mv`'d it dropped `Old.swift` from the set, and its lock was freed
   while that deletion was unmerged. Without detection git reports delete + add and both paths
   stay accounted for. The set is only ever larger, which is the safe direction here.

   **Known gap — case-only mismatch.** `normalize`/`pathsOverlap` are case-sensitive, so on a
   case-insensitive filesystem an agent that spells a path `sources/foo.swift` takes a lock that
   never matches git's `Sources/Foo.swift`. That is a *mutual-exclusion* hole (two sessions can
   hold "the same" file and not block each other), not a premature release, and fixing it means
   changing acquisition semantics — tracked separately.

3. **Lifecycle.** An archived or *finished* holder releases everything (`releaseAll`), preserving
   today's behavior that "a finished/put-away session holds nothing."

   **Exception — resumable terminals (2026-07-27).** `.error` and `.interrupted` are terminal
   *statuses* but resumable *chats*: an errored turn (backend crash, API failure, rate-limit
   abort) leaves the agent's dirty, unmerged edits on disk, and the user retries and keeps
   working in that same worktree. Releasing there violated invariant 4 outright and handed a
   sibling a file mid-edit — the reported integrity failure. Such a holder is **not** swept by
   lifecycle; it falls through to the content-verified landed check (2, above), which frees
   exactly what has landed and holds the rest. The idle backstop still applies (the same clock
   as a stale favorite), so a genuinely abandoned errored chat cannot strand a lock forever.
   A session **mid-transfer** is likewise not "gone" just because its controller was detached —
   the transfer quiesce commits its work but never merges it upward, so it is skipped too.
4. **Manual.** The "Release File Locks" button calls `releaseAll(openSessionID)` — kept as the
   escape hatch.

5. **Turn end (`releaseCompletedSessionLocks`).** A fifth path this doc previously omitted. On
   every classified turn end it frees the held paths with no unmerged divergence — work that
   landed, plus edit-gate locks the agent never actually wrote (which
   would otherwise pin a file until relaunch). Content-verified and fail-closed on a git error,
   exactly like (2).

   **Ordering + staleness (2026-07-27).** It runs at the *head* of the turn-end task, before the
   seconds-long disposition classification, for two reasons. It must fire on **every** ending —
   previously a turn with no assistant prose (the canonical interrupted-mid-tool-call case, the
   very leak it exists to reap) and the dead-wait continuation both returned before reaching it.
   And running late made it **stale**: a follow-up turn queued mid-turn starts the instant the
   previous one ends, and its edit gate acquires a path *before* the CLI writes it (§4.5) — held,
   not yet divergent, and indistinguishable from a never-written declaration. Reaping that hands
   a sibling a file mid-write. So the sweep additionally **fails closed while a turn is in
   flight**: it skips entirely and the next turn's end reaps both turns' declarations. Holding a
   stale declaration a little longer is recoverable (poll, lifecycle, manual button); releasing a
   live one is not.

Each release calls `poll(D)` so blocked waiters are granted immediately, not on the next tick.

**Stopped-wait recovery.** A provider may time out a blocking edit-gate request, or an agent may
end its turn, before `poll(D)` grants that request. The queue entry remains the availability monitor:
turn-end marks the exact wait-attempt UUID, and its later grant silently resumes the native session
with the intended task and paths. The resumed agent is told to re-read (the preceding holder may have
changed those files) and reissue the edit; the grant is already held by that session. UUID scoping is
important because a provider can retry a timed-out tool call while the first host request is still
queued. A grant which beats turn-end does not fire the monitor, so a healthy original tool call is
never duplicated. While queued, the terminal event uses the same structural background-wait state as
`nucleic_monitor`: the controller persists `.waitingBackground`, the chat reads **Monitoring…**, and
Done classification, notifications, autoship, auto-archive, and resource teardown stay suppressed.
The wait is not a lock-lifecycle boundary: locks this session acquired earlier remain held, and the
nvrsion turn-end/keep-warm paths plus periodic landed-lock reconciliation skip them until the recovery
turn starts. This preserves an atomic multi-file edit sequence instead of freeing its first files
while its later file is still queued. Explicit archive/delete/manual release still wins and cancels
queued acquisition normally.

**Mesh release fence (2026-07-21).** Each of the four release paths above is the *publication*
half of release: the domain's lock authority appends `released(paths, requiredHeads)` to the
Hydrangea lock ledger, where `requiredHeads` names the Hydrangea heads carrying the landed content —
for this (autoship/worktree) flow, the project-base `history` head covering the parent tip
that now contains the work, emitted synchronously at the landing site before the release is
appended (plus the session-branch `history` head for a nested child whose parent is another
session's branch). *Observation* is per-device: a device's sessions see the lock released —
and can be granted — only once that device holds those heads (manifests + shards, packs
applied, local refs fast-forwarded). The landing host holds them by construction, so local
behavior and a mesh of one are unchanged; a remote device that hasn't synced renders
`releasing — syncing files` and its acquires queue. Full spec: HYDRANGEA_SHARDING §17.4; the
nvrsion release path gets the same fence with the trunk `history` head (NVRSION §4).

### 4.5 Update-on-grant — bring parent (and ship target) in; re-ground the agent; pause on conflict

`grant(S)` does **not** resume the agent until its worktree reflects the latest of the refs S's work
is anchored to — and, because the agent `Read` the files *before* the lock, until the agent is told
what moved underneath it. Detection is **decoupled from the merge**: the agent's edits are uncommitted
mid-turn (commits are deferred to ship time), so a working-tree `git merge` frequently refuses on a
dirty tree, precisely when divergence is highest. So "did a requested file move?" is a commit-to-commit
diff (immune to the dirty tree), and the merge itself is best-effort.

```
grant(S, files):                        # `files` = the edit's locked set
    moved = {}
    for ref in dedup([S.parentTarget, S.shipTarget]):   # one ref when they coincide (the default)
        if ref is an ancestor of HEAD:  continue                     # nothing to pull (fast-path)
        moved ∪= `git diff --name-only preHEAD <ref> -- files`       # detection: dirty-tree-immune
        result = updateWorktree(S, ref)   ≡  best-effort `git merge <ref>` in S.worktree  (local; no fetch)
        switch result:
            case .clean:        continue                       # worktree now reflects ref
            case .conflicted:   `git merge --abort`; keep S's locks; mark S .updateConflict;
                                surface + denialNotice; stop reconciling
            case .dirtyRefusal: leave worktree; proceed on current base (still re-grounded by `moved`)
    if moved is empty:  resume S with .granted                       # agent's files didn't move
    else:               resume S with .grantedNeedsReground(files: moved, diff: scoped patch)
```

- **Two sources, deduped.** `parentTarget` (= `S.parentRef`, the fork base) is the **primary** source
  and the anchor for the lock domain, release accounting (§4.4), and the §5.2 cascade — it is how a
  parent session's in-progress work reaches a nested child. `shipTarget` (= `S.shipDestination`: a
  per-session `shipBranch`, else the project's `autoShipBranch`, else the fork base) is where S's
  work — and its siblings' — actually *lands*. When the two **diverge** (an override is set),
  update-on-grant reconciles against **both**. Otherwise a sibling that shipped its work to the ship
  branch and then released its lock would be invisible to the next granted session (which pulls only
  from `parentTarget`), and the staleness would surface only at S's own ship time. Reconciling against
  the ship target front-loads the same merge `resyncBranch` already performs *after* a ship. With no
  overrides the two coincide and this stays the single historical `git merge <parentRef>`.
- **Order & first-conflict-wins.** `parentTarget` is merged **first** (cascade + lock anchor), then
  `shipTarget`. The first ref that conflicts pauses S holding its lock; any earlier clean merge stays
  applied (monotonic progress toward the destination). Re-ground detection (`moved`) accumulates across
  every reconciled ref.
- **Local-only — no fetch.** Every reconciled ref is a *local* branch (fork base / cascade parent /
  ship target are all checked out and merged into locally, never an `origin/*` ref), and this runs on
  the grant hot path, so update-on-grant never `git fetch`es: a network round-trip per grant would add
  latency and a hang risk, and it would be redundant since sibling coordination is entirely local
  (every session shares this repo and lands work in local branches via `integrate`). A remote that
  advanced out-of-band is reconciled by the explicit sync path, not here.
- **Immediate grants run update-on-grant too.** A session that acquires with *no waiting* (its files
  were immediately free) still runs this, **guarded by** the `is-ancestor` fast-path (a cheap no-op
  when a ref hasn't advanced), so a freshly-granted session is never working against a stale parent —
  whether or not it had to wait. Only an already-held re-acquire short-circuits with no merge.
- **Re-ground.** `.grantedNeedsReground` keeps the lock but **blocks the agent's in-flight edit once**:
  the backend denies it with the scoped diff and a *transient/re-issue* message (not "stop"). The agent
  re-grounds and re-issues; the lock is held, so the retry re-grants instantly (no merge) and proceeds.
  This fires **at most once per file per parent content**, enforced by a per-session memory of the
  parent-side blob sha each re-ground was issued against (`SessionController.regroundedParentBlobs`,
  mirroring the nvrsion trunk's `observed` map). The held lock alone is NOT sufficient: the §4.4
  reconcile loop can release the lock between the re-ground and the agent's re-issue (the denied edit
  leaves the file matching the parent, so `unmergedFiles` reports it landed), and the retried acquire
  then re-runs update-on-grant from scratch — with a dirty-refused merge (`HEAD` never advances past
  the detection diff) the same stateless detection would re-fire forever, livelocking the agent in
  re-ground/release cycles. The content memory makes the retry `.clean` for already-seen parent
  content, and re-fires only when the parent moves the file *again*. Detection is scoped to the locked `files`,
  so an unrelated parent move stays silent; the diff is capped (~8 KB / 5 files), falling back to a
  re-read instruction. Coverage is the structured edit tools (`Edit`/`Write`/`MultiEdit`/`NotebookEdit`);
  the real payoff is `Write`/`MultiEdit`, which would otherwise silently clobber the merged-in change.
- **Clean** is the common path (the lock guaranteed no *sibling* touched these files; the
  parent may still have advanced via the parent session or unrelated files).
- **Conflict** is surfaced like an autoship conflict (a transcript note + a sidebar
  "needs attention" affordance, reusing the `autoShipFailed` UX vocabulary) and the session is
  **paused holding its lock** — it does not proceed and does not release until the human (or a
  follow-up agent turn) resolves it. This satisfies "once a session receives the lock, update
  its worktree to capture/propagate changes," with a safe failure mode.
- **Conflict carries its own `denialNotice` (2026-08-07).** The refusal reaches the agent as
  `.cancelled`, which is the *same* resolution a user's "Cancel" produces — so without a notice
  every gate in §4.6 fell through to its generic contention text and told the agent its edit
  "conflicts with another active Nucleic agent, and the user cancelled it — stop now and do not
  edit." Every clause is false here: the lock was **granted**, the session still holds it, no
  sibling is contending, and nobody cancelled anything. Claude agents obey the "stop" literally and
  abandon the turn, reporting a phantom cancellation (the reported symptom). `updateConflictNotice`
  is the `denialNotice` twin of the re-ground notice and says what actually happened, opens with the
  same *expected and recoverable — do not stop* framing, and — because `updateFromParent` runs
  `git merge --abort` before reporting, leaving a clean tree with no conflict markers and no
  `MERGE_HEAD` — tells the agent to **redo** the merge (`git merge <parentRef>`, resolve, commit)
  rather than to "resolve in the worktree", which pointed at a tree that had already been rolled
  back. The lock is still held, so the retry after reconciling re-grants instantly.

### 4.6 Edit-gate surface

`AppStore.arbitrate(sessionID:task:files:)`, invoked by edit interception, is a thin wrapper:

```swift
public func arbitrate(sessionID:task:files:) async -> ConflictResolution {
    switch await lockManager.acquire(sessionID, files: files) {
        case .granted:   return .proceed
        case .cancelled: return .cancelled
    }
}
```

The `Defer` / `Cancel` / `Wait for Access` prompt choices map onto: file a to-do / cancel /
enter the queue. `lockQueueSnapshot()` reads from `LockManager.snapshot(domain:)` instead of
`gatherActiveWork`.

**One seam, so one place to redirect (2026-08-05).** Because every provider's edit gate and the
raw-shell path below all funnel through this one call, Orchestra's supervisor-held locks (§11.1)
and its worker file scopes (§11.3) are implemented entirely inside it: `arbitrate` resolves the
lock owner before it acquires anything, and refuses an out-of-scope path before that. The outcome
gained a second optional field, `denialNotice`, so a refusal can carry precise agent-facing text
the way `refreshNotice` carries the re-ground diff; every gate below prefers it over its own
generic contention message. Two refusals now set it — an out-of-scope Orchestra worker (§11.3) and
an update-on-grant merge conflict (§4.5) — and both exist for the same reason: `.cancelled` is also
what a user's "Cancel" returns, so a refusal that *isn't* contention has to say so itself or be
misdescribed by the fallback.

**No denial tells the agent to stop (2026-08-07).** Contention never reaches a denial at all —
`acquire` parks the call until the holder's work lands, and a Claude agent waiting indefinitely on a
lock is exactly the intended behavior. So every message an agent can actually read here is either a
*user's own decision* (defer/cancel) or a *recoverable merge*, and in both cases the rest of the turn
is still worth doing. A "stop now and do not edit" is a directive the agent obeys literally, costing
the whole turn over one file; the generic texts instead name what didn't happen, say what to tell the
user, and end with "carry on with the rest of your task". (The asymmetry that surfaced this: Codex
agents wait briefly and then proceed regardless, so the wording only ever mattered for the agents
that honor it.) Asserted in `LockDenialWordingTests`.

**Raw-shell writes acquire through the same seam (2026-07-28; HYDRASHELL §5.6).** The structured edit
tools are no longer the only callers. A Bash command that authors a worktree file (`echo … > f`,
`cat > f`, `sed -i`, `tee`, `dd of=`, `truncate`) used to be *denied* by
`WorktreeMutationGuard` — it emitted no `fileChange`, so it would otherwise have written a file
nobody held. It now names its write targets, resolves them against the run's workdir (following
`cd` across the command line), and arbitrates them through
`ConflictCoordinator.arbitrateShellWrites` → `arbitrate`. Everything in this section then applies
unchanged: a contended path queues the Bash call, `.deferred`/`.cancelled` come back as a tool
denial, and a `refreshNotice` blocks the command once for a re-ground (§4.5). Release is likewise
unchanged — the write lands in the trunk and the content-verified reconcile (§4.4) frees it.

Two boundaries. A target that can't be named *before* the command runs (`patch` reading a diff, a
glob, an unexpanded `$VAR`) is still denied, because a lock needs a path. And a write **outside**
the worktree isn't a worktree mutation, so no lock is taken — the approval prompt and
`HostExecPolicy` remain its gate. What a static parse misses is caught after the fact by hydrashell's
`redirect` event (`AppStore.claimShellWrite`), which claims the lock **non-blocking**: the write
has already happened, so there is nothing left to gate, and a path another session holds is left
alone rather than queued behind.

**Every way of writing a file, not just redirection (2026-08-04).** The parse above was the whole
gate for a `Bash` call, and it modeled only redirection and the in-place editors — so a command
that put bytes in a file any *other* way read as writing nothing and ran with no lock at all. That
is not a gap hydrashell closes later: hydrashell observes redirections the **shell** performs, so bytes a child
process writes through its own descriptors emit no `redirect` event and never reach
`claimShellWrite`. Codex sessions found the hole and used it: blocked on the `apply_patch` tool by a
contended lock, the model re-ran the identical envelope as `apply_patch <<'EOF'` in a shell command
— which reaches the hook as `Bash` (codex normalizes it) and, worse, which codex applies
*internally* without spawning a process, so hydrashell sees literally nothing. Reproduced against
codex-cli 0.146.0; the file changed with the gate consulted and satisfied.

So `WorktreeMutationGuard` now models the rest of the ways an agent authors a file, each one
arbitrated exactly like `echo … > f` already was: a shell `apply_patch` (its envelope names the
files — parsed with `CodexToolGate.patchPaths`, so a shell invocation and a tool call can't
disagree), the copy family (`cp`/`mv`/`install`/`ln`/`rsync`, destination — a destination
*directory* still names `dir/basename(source)`), VCS content restores (`git checkout -- <paths>`,
`git restore <paths>`), inline interpreter programs (`python3 -c`, `node -e`, `perl -e`, a
`python3 - <<'PY'` heredoc — the program text is in the command, so a file-write call in it is read
and its literal target locked), and the payload of a nested `bash -c`. The unnameable half denies
as it always has: `git apply`/`am`/`stash pop` (targets inside the diff, like `patch`), a recursive
`cp -r`/`rsync -a` into the worktree, a pathspec naming a set (`git restore .`), and an inline
program writing through a path it builds at runtime. What stays out of scope is what genuinely
can't be seen — a program in a *file* (`python3 build.py`, `bash script.sh`) — and what is ordinary
tooling rather than authoring, which is the same line the redirection parse already draws at
`make > build.log`.

One more surface was ungated entirely: **`write_stdin`**. codex's shell tool is session-shaped —
`exec_command` starts a process and returns a `session_id`, and every later line typed into it
arrives as `write_stdin`, which (verified against 0.146.0) fires no `PreToolUse` hook for the
command it carries. A session opened with a harmless first command was therefore an unlimited
supply of unlocked writes. `CodexToolGate.classify` now arbitrates the typed text as shell input,
alongside `unified_exec`, codex's own name for that session-shaped tool.

**Codex acquires through a `PreToolUse` hook, not an approval (2026-07-30).** The seam above is
reached differently per provider, and Codex had **no** working path to it. Claude routes every tool
call through `canUseTool`, so each `Edit`/`Write`/`MultiEdit` and each raw-shell write arbitrates.
Codex has no client-side choke point: it edits with its internal `apply_patch` tool (the
`*** Update File:` envelope — invoked directly, or as `tools.apply_patch(…)` from inside a code-mode
`exec` isolate, which is what the newer models do), and Nucleic only ever saw that as an
`item/fileChange/requestApproval`. Codex sends that approval **only when its policy doesn't already
allow the write**, and Nucleic runs it `approvalPolicy = on-request` with (inside a control
container, where its own bwrap sandbox can't nest) `sandbox = danger-full-access` — so a patch inside
the writable roots was auto-approved, the arbitration in `CodexAppServerBackend` never ran, and
**every Codex edit landed unlocked**. `codex exec` was worse: `--ask-for-approval never` means no
approval exists at all. The damage surfaced later as autoship merge conflicts and clobbered sibling
work, exactly as §0.1's leak did.

The fix (`CodexToolGate`, `Sources/NucleicCore/Codex/`) uses codex's Claude-Code-compatible
**`PreToolUse` hook**, which *is* the analogue of `canUseTool`: codex runs it **synchronously before
the tool executes**, it fires for the nested code-mode tools as well as top-level ones, and
`permissionDecision: "deny"` blocks the call and hands the model the reason ("Command blocked by
PreToolUse hook: …"). `allow`/`ask` are not honored — deny-or-nothing, which is all a lock gate
needs. Two shapes arrive and both map onto paths this doc already specifies:

| `tool_name` | `tool_input` | arbitrated as |
| --- | --- | --- |
| `apply_patch` | `{command: "*** Begin Patch…"}` | the envelope's `Add`/`Delete`/`Update File` + `Move to:` paths → `arbitrate` (§4.2), i.e. an `Edit` |
| `Bash` | `{command: "echo … > f"}` | `arbitrateShellWrites` (above) — codex normalizes its shell tool to `Bash`, so the Claude/Grok logic applies verbatim |

Everything else (`view_image`, `update_plan`, `web_search`, Nucleic's own MCP tools) is allowed
without touching the lock system. Mechanics that matter:

- **Where the hook lives.** Declared in the container's **root-owned** managed config
  (`/etc/codex/managed_config.toml`, written by the container seed beside hydrashell's operator policy —
  HYDRASHELL §4.3), not in the agent-writable `$HOME/.codex`. Codex reports a managed hook as
  `trustStatus: "managed"`, so it runs with no trust prompt and no `hooks.state` hash bookkeeping, and
  it covers **every** codex in the box — app-server, `codex exec`, a nested `codex` the agent runs
  itself. A gate the gated party can delete is not a gate.
- **Blocking is the point.** The hook POSTs to `/pre-tool-use` on the per-container control server and
  the request stays open while the session sits in the waiter queue (§4.3) — the tool call parks
  instead of racing, exactly as an `Edit` does.
- **A timed-out hook fails OPEN** (codex runs the tool anyway), so the hook answers on its own
  deadline (840 s) *inside* codex's (900 s), returning a retryable "still queued" denial rather than
  letting the timeout elapse into an unlocked edit.
- **Failure posture, deliberately asymmetric.** Not wired (no gate URL/token — a codex outside a
  Nucleic Control run) → **allow**: there is no lock domain, and a coordination gap must never block
  an agent (`ConflictCoordinator` is fail-open by contract). Wired but unanswerable (unreachable, 401
  from a retired token, unreadable reply) → **deny**: we know a lock should be taken and can't be, and
  an unlocked edit is the one outcome that silently corrupts a sibling's work.
- **Scope** is locking's own (§4.4): Nucleic Control containers. A host (unsandboxed) codex run starts
  no control server, so there is no gate endpoint to consult — the same boundary the `git`/`gh`
  interceptors have.
- **In the transcript, the lock precedes the card.** A Claude edit's card anchors at its tool-use
  *start*, before `canUseTool` acquires, so its `waiting`/`acquired` notes fold *backward* onto a card
  already in view. A Codex write has no such start: the gate above runs before `apply_patch` applies,
  and the card is synthesized from the `fileChange` the patch emits *after* it lands (Codex reports
  its native writes as bare `fileChange` events with no tool lifecycle — `TranscriptProjection`
  normalizes those to an `Edit` card so they group, summarize, and bracket their locks exactly as a
  Claude edit does). So those notes fold *forward* instead, onto the adjacent run of file-change
  cards; the later `released` still folds backward onto the same card. Either way the whole
  waiting → acquired → released trail rides the card rather than floating beside it.

The `requestApproval` arbitration stays as a second gate for a run whose policy *does* ask; double
arbitration is free, since a path this session already holds re-grants instantly (§4.2).

---

## 5. Nested worktrees (end-to-end)

### 5.1 Creating a child session

A child is created exactly like any session, with the parent's branch as the base:

```swift
createSession(in: project, title: …, base: GitRef(parent.session.branch), …)
// → parentRef = parent.branch, parentSessionID = parent.id  (auto-detected, §3.2)
```

UI entry points:
- **Session context menu / dashboard:** "New child session…" on any active session.
- **Add / Move flows:** a parent picker in the create sheet (extends the flows touched in
  `a897474 "Add clone + Nucleic Control to Add Project and Move flows"`), defaulting to a
  project branch (top-level) but allowing "under <session>".

### 5.2 Cascade — re-target to grandparent

When a parent `P` lands (merges into its own parent `G`) and its worktree is discarded — or
`P` is archived/removed — every child `C` with `parentSessionID == P` is re-targeted:

```
onParentResolved(P):
    G = (P.parentSessionID, P.parentRef)             # grandparent (may be a project branch)
    for C in children(P):                            # parentSessionID == P
        C.parentRef       = G.ref                    # new release target + update-on-grant source
        C.parentSessionID = G.sessionID              # nil if G is a project branch
        lockManager.retarget(C, to: G.ref)           # §5.3 — rootRef (lock domain) is unchanged
        note(C, "parent ‘\(P.title)’ landed — now based on \(G.ref)")
```

If `P` was top-level (`G` is a project branch), children re-target to that branch — the tree
collapses toward the root as work lands. Cascade is recursive only in the sense that each level
re-targets to *its* grandparent when *its* parent lands; a single merge re-targets one level.

### 5.3 Re-target only moves the release target

Because the lock domain is `rootRef` and **`rootRef` is invariant under cascade** (C's root was
always the tree's top-level branch, not P's branch), re-target does **not** migrate locks between
domains — there is nothing to move. It only rewrites C's *release target*:

```
retarget(C, to: newParentRef):
    C.parentRef = newParentRef     # release condition + update-on-grant source now point here
    # held locks stay exactly where they are (same rootRef domain, same queue)
    poll(C.rootRef)                # newParentRef may already contain C's work ⇒ release/grant now
```

The only observable change: C now releases a lock when its file lands in the **grandparent** (its
new `parentRef`) rather than the gone parent, and its next update-on-grant merges the grandparent
in. No file is re-contended and no work is lost, because the domain — and therefore every
holder/waiter relationship — is unchanged. (This is simpler than the original per-domain sketch
precisely because per-root-tree keeps the whole subtree in one domain.)

### 5.4 Orphan handling

Startup reconciliation (extends WORKTREE_MANAGER §8) and live checks:
- A child whose `parentSessionID` no longer resolves (parent record gone without a clean
  cascade — e.g. a crash mid-merge) is re-targeted to the nearest surviving ancestor, or to
  `project.defaultBranch` if none survive, and flagged in the UI.
- A child whose `parentRef` branch no longer exists in `git` is likewise re-pointed to
  `defaultBranch` and flagged.
- The dependency tree view (§8) renders orphans distinctly until resolved.

---

## 6. Persistence — reconstruct held locks from git on launch

Lock **ownership** is reconstructable from git: a session holds a lock on each file it has
changed but not yet landed in its parent — exactly its `unmergedFiles` (§4.4), in its root-tree
domain. So rather than a persisted table, held locks are **rebuilt at launch** from that
authoritative state. This is *not* the old ongoing git-derivation (at runtime locks are explicit
and authoritative in the `LockManager`); it is a one-time cold-start seed.

### 6.1 Launch reconstruction (extends WORKTREE_MANAGER §8)

After sessions load (`AppStore.loadSessions` reconstructs the controllers), `reconstructLocks`
runs:

1. For each **live** session (non-terminal, non-archived, worktree-backed), compute its
   `unmergedFiles` and seed a held lock on each path, keyed by its `rootRef` domain.
2. `LockManager.restore` grants each path to the first claimant and **skips a path already
   held**, so a stale double-claim can't overwrite a live one.
3. Start the reconcile loop, so any reconstructed lock whose work has since landed releases on
   the next pass.

It is **self-correcting**: already-landed work isn't in `unmergedFiles`, so no stale lock
survives a restart — without the launch-time landed-sweep a persisted table would need.

### 6.2 Why queue order isn't persisted

A waiter is a *live* `CheckedContinuation` for an agent blocked mid-turn. A restart kills those
agent processes, so there's no continuation to resume and no agent waiting — a persisted queue
slot would be inert. Queued sessions simply re-acquire (and re-queue) on their next edit; held
*ownership* is what matters across a restart, and §6.1 restores it. (A SQLite `file_lock` table
could replace reconstruction later if launch-time git cost ever matters; it would still need the
same landed-sweep that reconstruction gets for free.)

---

## 7. Swift surface (the stable contract)

*(2026-07-21: home is now `Sources/NucleicCore/Hydrangea/HydrangeaLockManager.swift`, and the actor
is named `HydrangeaLockManager` (`HydrangeaLockManager.swift:119`); the contract
below is unchanged, plus ledger-append/fold collaborators and the authority proxy —
HYDRANGEA_SHARDING §17.5, §17.7. Elsewhere in this doc `LockManager` names the *role*, not the
Swift type.)*

```swift
public actor HydrangeaLockManager {
    // Wiring (set once by AppStore, mirrors MergeQueue.setIntegrator).
    public func setCollaborators(
        context: @escaping @Sendable (SessionID) async -> LockContext?,
        updateWorktree: @escaping @Sendable (SessionID) async -> UpdateResult,
        landed: @escaping @Sendable (SessionID, [String]) async -> Set<String>)

    // Acquisition (LOCKING §4.2). Suspends until granted or the caller is gone.
    public func acquire(_ session: SessionID, files: [String]) async -> AcquireOutcome

    // Release (LOCKING §4.4).
    public func release(_ session: SessionID, paths: [String])   // partial
    public func releaseAll(_ session: SessionID)                 // mediated / lifecycle / manual

    // Cascade (LOCKING §5).
    public func retarget(_ session: SessionID, to newParent: GitRef) async

    // Maintenance + introspection.
    public func poll(_ domain: LockDomain) async                 // also runs on a backstop timer
    public func snapshot(domain: LockDomain?) async -> LockQueueSnapshot   // for the UI (§8)
}
```

*(**Superseded** 2026-08-15, as-built. Two corrections to the block above. (1) `AcquireOutcome` has
**four** cases, not the two sketched here and in §4: `.granted`,
`.grantedNeedsReground(files:diff:)`, `.cancelled` and `.updateConflict([String])`
(`HydrangeaLockManager.swift:24–37`). The mesh wire collapses `.granted` / `.grantedNeedsReground` /
`.updateConflict` to `.granted`, because update-on-grant runs on the session's own host. (2)
`setCollaborators(...)` is not one call: the surface is **five** separate setters
(`HydrangeaLockManager.swift:146–150`) — `setReapCheck`, `setUpdateOnGrant`, `setLockEventHandler`,
`setLedgerAppend`, `setFenceCheck`. Each is last-writer-wins, and each has a load-bearing "unset ⇒"
default; an unset `fenceCheck` means **every fence is satisfied**, so it must never be left unset on
a route that has a fence.)*

`LockQueueSnapshot` / `FileLock` / `LockParticipant` / `WaitingSession`
(`Sources/NucleicCore/Conflict.swift`) are reused unchanged, now sourced from `LockManager`
records rather than `gatherActiveWork`, and filterable per domain.

### 7.1 What gets retired

| Removed / refactored | Replaced by |
| --- | --- |
| `AppStore.gatherActiveWork` (as the lock source) | `LockManager.held` records |
| `forciblyReleased`, `grantedFootprints`, `conflictWaiters`, `pollWaiters`, `startWaiterPollIfNeeded`, `waiterPollInterval` | `LockManager.queues` + `poll` + persisted state |
| `forceReleaseLocks` semantics (footprint suppression) | `LockManager.releaseAll` (true release) |
| `handleShipUpdate(.merged)` → `forceReleaseLocks` | → `lockManager.releaseAll` after clean integrate |
| `arbitrate` body | thin wrapper over `acquire` (§4.6) |
| `lockQueueSnapshot` body | `LockManager.snapshot` |

`SessionController.unmergedFiles` survives but is repointed to `parentRef` and is used for the
diff/UI and as the basis of `hasLanded`, not as the lock authority.

---

## 8. UI (macOS + iOS)

- **Dependency tree view** (dashboard): sessions rendered as a tree by `parentSessionID`, each
  node showing its domain's lock state (holders / waiters) and ship status. Orphans (§5.4)
  marked distinctly.
- **Lock queue viewer:** the existing holders/waiters view, now per-domain, reading
  `snapshot(domain:)`. "Blocked by" links resolve within the domain.
- **Update-on-grant conflict / pause:** reuse the autoship-conflict surface (transcript note +
  sidebar "needs attention") for `.updateConflict`; offer "redo the merge in the worktree" (the
  reported merge was aborted, so there is nothing half-resolved to finish — §4.5) or "hand to a
  new agent turn" (WORKTREE_MANAGER §9.5 conflict-to-agent loop).
- **Create-child flow:** parent picker in the new-session sheet + "New child session…" action.
- **iOS parity (SYNC_PROTOCOL):** sync `parentRef`, `parentSessionID`, and per-domain lock
  snapshots so the remote app renders the tree and lock/wait state read-only. New fields are
  additive to the wire model.

---

## 9. State transitions

### 9.1 A lock's life

```
        acquire (delta free)            merge into parent (mediated OR detected)
 (none) ──────────────────▶ held ───────────────────────────────────────────▶ released
            │                  ▲                                                   │
            │ delta contended  │ poll grants when delta frees                      │
            ▼                  │                                                    │
         queued ──────────────┘                                                    │
            │  demote one place each pass while next-up & blocked                  │
            │  session terminal/archived/gone ─────────────────────────▶ released ◀┘
```

### 9.2 Release-trigger truth table

| Event | Lock on landed file? | Mechanism |
| --- | --- | --- |
| Autoship merge succeeds | Released | Mediated (`releaseAll` after `.merged`) |
| Agent runs `git merge` itself | Released | Detected (`hasLanded` poll) |
| User merges in a terminal | Released | Detected |
| Session commits but doesn't merge | **Held** | Still differs from parent |
| Session has uncommitted edits to the file | **Held** | Active work differs from parent |
| Unrelated untracked file appears | Unaffected | Per-file check ignores it |
| Agent `git stash`es / `reset --hard`s / reverts the edit | **Held** by the poll, reaped at turn end | Content matches the parent but the parent never moved — not a landing (§4.4.2) |
| Rebase/merge/cherry-pick in progress in the worktree | **Held** | Transient tree — release never acts mid-operation (§4.4.2) |
| Lock on a directory/area, unmerged file under it | **Held** | Overlap match, not string equality (§4.4.2) |
| Session `git mv`s a file it edited | **Held** (both paths) | `--no-renames`, so the source path stays visible (§4.4.2) |
| Session archived / finished | Released (all) | Lifecycle |
| Session errored / interrupted (resumable), work unmerged | **Held** | Resumable terminal — content check only (§4.4.3) |
| Session errored / interrupted, then idle past the archive clock | Released (all) | Lifecycle backstop |
| Session mid-transfer (controller detached) | **Held** | Not gone — quiesce commits, never merges up (§4.4.3) |
| Orchestra worker reaches Done or is explicitly archived | Unaffected | It never held a lock — its supervisor does (§11.1) |
| Orchestra supervisor's turn ends, workers still running | **Held** | Fail-closed: `hasLiveOrchestraWorkers` blocks lifecycle release (§11.1) |
| Orchestra supervisor's last worker finishes, work unmerged | **Held** | Ordinary rule — the supervisor's tree still differs from the parent |
| "Release File Locks" pressed | Released (all) | Manual |

*(2026-07-21: every "Released" above is the release **publication**; a given device
additionally observes the release only once it holds the landed content via Hydrangea —
HYDRANGEA_SHARDING §17.4.)*

---

## 10. Test matrix

Built on the existing hermetic git-temp-repo harness (`AppStoreTests`, `AutoshipMergeTests`,
`MergeQueueTests`, `ConflictDetectorTests`). New: `LockManagerTests`, `NestedWorktreeTests`,
`OrchestraSupervisorLockTests`, `WorkerHandoffTests`.

| # | Scenario | Asserts |
| --- | --- | --- |
| 1 | Two siblings, disjoint files | Both acquire immediately; no queue |
| 2 | Two siblings, same file | Second queues; granted after first's file lands |
| 3 | All-or-nothing | Fresh session needing {A,B}, B held → holds **neither** A nor B while queued |
| 4 | Hold-edited-queue-for-delta | Session holding {A}, needs contended {B} → keeps A, queues for B only |
| 5 | Demotion | Blocked next-up yields; a ready waiter behind it is granted same pass; FIFO kept for the contended file |
| 6 | Release on mediated merge | Autoship `.merged` → `releaseAll`; waiter granted |
| 7 | **Release on agent merge** (the bug) | Agent `git merge` in worktree → `hasLanded` poll → released; waiter granted |
| 8 | No release on bare commit | Commit without merge → lock retained |
| 9 | Residue can't pin | Untracked junk present, file landed → released |
| 10 | Parent isolation | Sessions in domains "dev" vs "main" editing same path → no contention |
| 11 | Update-on-grant clean | Granted waiter's worktree contains parent's latest before it proceeds |
| 12 | Update-on-grant conflict | Conflicting parent advance → lock held, session paused, surfaced. The agent's refusal carries a `denialNotice` naming the conflicted files and the `git merge <parentRef>` that redoes the rolled-back merge — never the generic contention text, and never a stop directive (§4.5) |
| 13 | Cascade re-target | Parent merges → child's `parentRef`/domain rewritten to grandparent |
| 14 | Lock migration on re-target | Child's held locks carried to grandparent domain; contended delta queued |
| 15 | Persistence/reconcile | Locks + queue survive restart; landed-during-downtime locks reaped; order preserved |
| 16 | Orphan | Parent vanished → child re-targeted to nearest ancestor / default, flagged |
| 17 | Mesh release fence (2026-07-21) | A remote member without `requiredHeads` still sees the lock held (`releasing — syncing files`); it observes release — and can be granted — only after manifests + shards are held and packs applied (HYDRANGEA_SHARDING §17.9) |
| 18 | **Codex edit acquires** (2026-07-30) | A `PreToolUse` `apply_patch` call locks the envelope's paths before the patch applies; a contended path parks the tool call and it proceeds once the holder's work lands |
| 18b | **Orchestra siblings share a file** (2026-08-05) | Two workers of one supervisor editing the same path both proceed with no queue; the lock is recorded against the **supervisor**, and an unrelated chat in the domain still queues behind it (§11.1) |
| 18c | Orchestra scope refusal | A worker editing a path outside its assigned `files` comes back `.cancelled` with a `denialNotice` naming the refused path and restating the assignment, and nothing is locked for it; a directory scope covers files beneath it; a worker with no scope is unrestricted. The relay is asserted at the shared shell gate (`arbitrateShellWrites` prefers the notice over the contention text on both refusal shapes); the six provider gates repeat that one pattern (§11.3) |
| 18c-2 | **Orchestra scope widening** (2026-08-07) | A supervisor's `nucleic_reply_to_worker` carrying `files` re-scopes the parked worker *before* it resumes, so the edit refused by 18c now arbitrates clean and the worker's original entries survive; `scope_mode:"replace"` drops them instead; `nucleic_update_worker` does the same for a worker that isn't asking, and moves a running worker between batches (waking a `supervise(batch:)` waiter whose batch just lost its last runner). A worker of a *different* supervisor, a worker with no live run task, and a batch change on a sequence step are each denied (§11.5) |
| 18d | Orchestra release fail-closed | A supervisor whose turn ended with live workers keeps its locks; a worker reaching Done or later archived by `archive_subsession` releases nothing (it held nothing) (§11.1) |
| 18e | Orchestra worktree inheritance | A spawned worker's `worktreePath`/`branch`/`parentRef`/`rootRef` equal its supervisor's, its `baseSHA` is `nil`, and no worktree is cut for it — so discard/reclaim paths skip it (§11.1) |
| 18f | **Subagent work goes home** (2026-08-05) | A blocking subagent's edit is in the *parent's* worktree, on the parent's branch, when its run returns, and the parent's tool result says where it landed; the worker forked from the parent branch with `shipBranch`/`parentRef`/`rootRef`/`parentSessionID` wired to it; a subagent that edited nothing merges nothing; an inheriting Orchestra worker's handoff is a no-op even with edits in the shared checkout; a parent branch that moved under the subagent yields a reported conflict with both branches intact and the parent's tree clean (§11.4) |
| 18g | **Orchestra write-scope ledger** (2026-12-10) | An overlapping claim is refused with the owner named and creates no session; `shared:true` + a `region` on both sides is the only way two claims coexist; a dispatch with neither `files` nor `read_only` is refused; a read-only worker is refused every write; the supervisor holds the lock for a claim before the worker starts, and a claim on a file an outside chat holds parks the worker (not the dispatch); `check`/`transfer`/`release` maintain the table; sequence steps may share a file, batch tasks may not; teardown clears every row (§11.8) |
| 19 | Codex gate fail-closed | A wired hook whose gate is unreachable / answers 401 denies the call (patch NOT applied, model told to retry); an unwired hook allows |
| 20 | **Re-routed edit still acquires** (2026-08-04) | The same edit written any other way — `apply_patch <<'EOF'` in a shell command, `cp`/`mv` over the file, `git restore` of it, `python3 -c "open(…,'w')"`, `bash -c` around any of them — locks the same paths the structured edit would; what still can't be named (`git apply`, `cp -r`, a runtime-built path) is denied, not waved through |
| 21 | **No denial says "stop"** (2026-08-07) | Every generic `.deferred`/`.cancelled` text — at the shared shell gate and the Codex patch gate, and matched at the Claude/Grok edit gates — names what didn't happen, says what to tell the user, and ends "carry on with the rest of your task", with no stop directive anywhere; a refusal carrying a `denialNotice` is relayed verbatim instead (§4.6) |

*(**Correction** to row 14, 2026-08-15: "carried to grandparent domain" is pre-invariant-2 language.
A cascade re-target does **not** migrate domains — parent and child share one root-tree domain
(invariant 2, §1), so there is nothing to move. §5.3 is normative: re-target rewrites only the
**release target**. Implementing row 14 as written would create a domain migration that must not
exist.)*

**Remote-session authorization — normative elsewhere.** *(2026-08-15.)* This document states no
rules for lock verbs arriving over the mesh wire, and deliberately does not restate them. The five
refusals an implementer must preserve — acquire refuses a session id that is locally live on the
authority, and one already claimed by another device while that device still holds locks; release is
honoured only from the owning device, and only for the project it was acquired under; and every
refusal leaves the lock **held** (fail closed) — are normative in `HYDRANGEA_SHARDING.md` §17.5
(`:982–999`). `requiredHeads` on a release is a **liveness hint, never a proof of landing** (the
fence of row 17); trusting it off the wire is sound only because the release itself is authorized.
The two are load-bearing on each other and must be changed together.

---

## 11. Orchestra — supervisor-held locks and worker file scopes (2026-08-05)

Orchestra fans one chat's work out across many worker sessions. Under §2 those workers are
ordinary sessions in the same tree, so they contend with each other: two workers the supervisor
sent at the same file serialize, and the second one waits for work that will never "land in the
parent" while its sibling is still running. That is the correct answer for two *independent*
chats and the wrong one for two leaves of a single plan — the plan already decided who touches
what, so the lock system was re-deciding it, worse and later.

This section replaces contention *inside* a fan-out with the supervisor's own plan, and leaves
contention *between* the fan-out and every other chat exactly as §2 defines it.

### 11.1 The supervisor is the holder of record

**Every lock taken for a worker's edit is acquired, held, and released by its supervisor**, not
by the worker. `AppStore.orchestraLockOwner(of:)` maps a session to its lock owner: a session
whose `rootSpawnedBySessionID` names a live, Orchestra-active chat locks as that chat; everything
else locks as itself. `AppStore.arbitrate` resolves the owner first and then does all of its lock
work — `wouldBlock`, `contendedHolders`, `acquire`, `seedMaterializedLockWork`, update-on-grant —
against the owner, while the *agent-facing* replies (contention notes, re-ground notices, the
refusal) still go to the worker that stalled, because that's the agent that has to act on them.

Two consequences fall out of the re-entrancy already in `HydrangeaLockManager.acquire` (a request
for paths the session already holds is granted immediately, `needed.isEmpty`):

- **Siblings never contend.** Worker B's edit to a file worker A is holding re-grants instantly,
  because to the lock manager it is the same holder asking twice. Several workers edit one file
  at once — the point of the change.
- **Outsiders are unaffected.** An unrelated chat in the same domain sees one holder, the
  supervisor, and queues behind it exactly as before. The fan-out looks like a single editor from
  the outside, which is what it is.

Concurrent sibling requests can also overlap only partly: one worker may park an all-or-nothing
request for `{blocked, free}` while another worker acquires `{free}` for the same supervisor.
Accordingly a queued waiter's `delta` is its original request, not its permanent status. Every
scheduling pass and lock snapshot subtracts paths that supervisor now holds, update-on-grant runs
only for the still-unowned portion, and an acquisition in another lock domain never counts. This
keeps the queue truthful (`free` is held, not simultaneously shown as waited-for) without weakening
the intentional “hold edited, queue for delta” rule between genuinely different paths.

**Workers write into the supervisor's worktree.** `createSession(inheritWorktreeFrom:)` gives a
worker the supervisor's `worktreePath`, `branch`, `parentRef` and `rootRef`, and no `baseSHA` of
its own. This is not a convenience — it is what makes the model sound:

- Release is "the held file's content landed in the parent" (§4.4), evaluated in the *holder's*
  worktree. If workers edited their own checkouts, the supervisor's tree would show no
  divergence and its locks would release while the work was still being written.
- "Two workers in one file" only means anything in one file. In separate worktrees they would be
  editing two copies, and the conflict the lock was meant to prevent would simply be deferred to
  the merge.
- Update-on-grant (§4.5) pulls the parent into the tree the edits are happening in, and the
  re-ground diff it hands back describes content the worker is actually looking at.

Because a worker's `baseSHA` is `nil`, every worktree-removing path (`deleteProject`,
`restoreReclaimedWorktree`, the reclaim sweep, `SessionController.discard`) skips it — a worker
can be archived, deleted, or reclaimed without touching the checkout it borrowed.

**Release is fail-closed while workers are live.** `releaseCompletedSessionLocks` already skips a
session with a turn in flight, but a supervisor's turn legitimately ends while its workers keep
running (the automatic-continuation nudge starts the next one). `hasLiveOrchestraWorkers` is the
second guard: a supervisor with any registered worker run task releases nothing, whatever its own
status says.

### 11.2 The plan carries the scope

Since the lock manager no longer separates siblings, the supervisor must. Both dispatch tools
take a per-task write scope:

```
files: [{ path: "Sources/NucleicCore/AppStore.swift", region: "the arbitrate function" }, …]
```

`path` is a worktree-relative file the worker may modify; `region` is what in that file the
worker owns, in the supervisor's own words. It rides on `nucleic_delegate_plan`'s per-task object
and on the supervisor's `nucleic_worker` (the blocking, non-Orchestra subagent shape doesn't
take it — it locks under its own session as any chat does). `OrchestraFileScope` carries it
through `Backend.swift`; a bare string is accepted in place of an object and read as
"the whole file".

At spawn, `AppStore.orchestraScopeBriefing` renders the scope as a paragraph prepended to the
worker's opening prompt, and the scope is recorded in `orchestraWorkerScopes` **before** the
worker's first turn starts (`startRun: false` until the run task claims a slot). The supervisor's
standing prompt (`OrchestrationMode.consentPrompt`) tells it why the scopes matter; the worker's
(`workerBriefing`) tells it that its scope is binding and that a sibling may be inside the same
file right now.

**`region` is advisory, `path` is enforced.** No static rule can check "the `arbitrate`
function", so the region is communicated, not verified — it is instructions to the worker, and
its precision is the supervisor's responsibility. This is the deliberate trade: within a file,
separation is by plan rather than by mechanism. A change that must be made coherently across a
file belongs to one worker.

### 11.3 Enforcement at the edit gate

`AppStore.arbitrate` checks the requester's scope before it touches the lock manager. A candidate
path that overlaps no entry in the worker's scope (`ConflictDetector.pathsOverlap`, so a
directory scope covers files beneath it) is refused with `.cancelled` plus a `denialNotice` —
`ArbitrationOutcome`'s counterpart to `refreshNotice` — naming the out-of-scope files, restating
the assignment, and telling the worker to ask via `nucleic_ask_supervisor` rather than route
around the refusal. A worker with an empty scope is unrestricted (the supervisor gave no scope),
and a non-worker session is never checked.

Every gate in §4.6 prefers `denialNotice` over its own generic "another agent holds this" text:
`canUseTool` (Claude), `CodexToolGate` (both codex backends), the app-server approval path,
`GrokBuildBackend`, `GrokACPBackend`, and `ConflictCoordinator.arbitrateShellWrites` for raw-shell
writes. So the refusal reaches the worker the same way whatever provider it runs and whichever
way it tried to write the file — the single-chokepoint property of §4.6 is what makes one check
cover them all. The update-on-grant conflict notice (§4.5) rides the same field through the same
six gates.

The scope is cleared when the worker's run task finishes, alongside its run-task entry.

### 11.4 A subagent's edits go home (2026-08-05)

**A subagent's work belongs to the chat that spawned it, and lands there the moment its run
ends.** A subagent session is archived a line after it finishes; anything it wrote that is not in
the parent's tree by then is stranded on a branch nothing will ever open again. So there is one
guarantee for both spawn shapes — the parent ends up holding the work — reached two different
ways, decided in one place, `AppStore.landWorkerWork(_:)`:

- **It shares the parent's checkout** — the Orchestra worker (§11.1, `inheritWorktreeFrom`). Its
  edits are already in the supervisor's worktree, on the supervisor's branch. There is no branch
  of its own to merge and nothing to report: `landWorkerWork` returns `nil`. This is the
  structural half of the guarantee, and it is why the inheritance is not a convenience.
- **It cut its own worktree** — the blocking subagent (`runBlockingWorker`), including one an
  Orchestra worker spawned in turn. It forks from the parent chat's branch and squash-merges back
  into it: `base:` and `shipBranch:` are both the parent's branch at creation.

`shipBranch` is set at creation rather than after the fact, for two reasons. It must be in place
before the worker's first turn can edit anything, because update-on-grant reconciles against the
ship target (§4.5) — a worker that pulled the *project default* into its tree mid-turn would be
merging the wrong branch in. And it must be an explicit per-session override, because
`Session.shipDestination` ranks a project-wide `autoShipBranch` above `parentRef`: without it, a
project that ships to `staging` would send its subagents' work to `staging` too. Naming the
parent's branch as `base` also makes the worker a nested child in the lock model (§3.2) — same
`rootRef`, so it contends with its parent's tree rather than forming a tree of its own.

The merge goes through the same `MergeQueue` autoship uses, tagged `ShipKind.workerHandoff`.
The queue gives it what autoship gets: FIFO per target, so several subagents coming home to one
parent land one at a time against the live tip, and `GitWorktreeManager.integrate` semantics, so
the merge happens in the target branch's *own checkout* (the parent's worktree), local dirt is
stashed and restored around it, and a clash aborts with both branches intact rather than
clobbering. What the kind changes is eligibility: `performShip` asks the autoship questions
(`autoShip` armed, idle, last turn classified `.completed`, not archived) only of an `.autoship`
request. A handoff is authorized by the worker's run task having *ended* — that is the authority
that the turn is over — so it requires only that the session really is a spawned worker with a
checkout of its own. The Control gate and the non-empty-footprint check still apply to both.

Two ordering rules make it work:

1. **Ship before archive.** Every ship path skips an archived session, so `landWorkerWork` runs
   *before* `setSessionArchived` in `runBlockingWorker`, `runOrchestraWorker`, and
   `runReboundOrchestraWorker`.
2. **Land on every ending.** Completed, errored, or interrupted — a worker that made edits and
   then failed still made them. Handing them to the parent, which can read, keep, or revert them,
   is strictly better than leaving them where only a branch listing would ever show them.

The outcome is reported to the parent's agent in the text it already reads (the blocking
subagent's tool result; the coordinator's `complete`/`fail` message for an Orchestra worker):
where the work landed, or that it did **not** land, which files clashed, and that the subagent's
branch is intact and needs reconciling. A conflict the parent never hears about is a silently
half-finished task.

**Accepted limitation.** A subagent with its own worktree forks from the parent's last *commit*,
so the parent's uncommitted work is not visible to it and can conflict with the handoff. That is
strictly better than the previous behaviour (fork from the project default, then abandon the
branch), and the conflict is reported rather than resolved — the two-worktree shape is the
non-Orchestra one, where the parent is idle while the subagent runs anyway.

### 11.5 Widening a scope mid-run (2026-08-07)

**A scope is not write-once.** §11.3's refusal tells the worker to ask its supervisor for the file
rather than route around the block — but for that to be more than advice, the supervisor has to be
able to say yes in a way the machine hears. It couldn't: `orchestraWorkerScopes` was written only
at spawn and at re-bind, and re-bind requires the worker to be *between turns*, which a worker
parked in `nucleic_ask_supervisor` is not. A supervisor answering "yes, go ahead" in prose changed
nothing, the worker's retry hit the same refusal, and the pair could loop until the turn ended.

Two supervisor-only tools close it, both landing in `AppStore.updateOrchestraWorker`:

- **`nucleic_reply_to_worker` takes `files`** — the grant rides along with the answer, for the
  worker that is asking. This is the common case.
- **`nucleic_update_worker`** — `worker_id` plus `files` and/or `batch`, for a worker that hasn't
  asked but that the supervisor has decided needs a different scope or group.

The rules:

- **`path` enforcement is unchanged.** A grant edits the same `orchestraWorkerScopes` entry
  §11.3 reads; it adds no new gate and removes none. `region` stays advisory prose.
- **Only the supervisor that spawned the worker may change it**, checked against
  `spawnedBySessionID` in the database — knowing a worker's id is not enough.
- **Additive by default.** `scope_mode: "replace"` sets the scope outright, which is the only way
  to *narrow* a worker; `add` unions on the normalized path, so re-naming a path rewords its
  `region` instead of duplicating the entry (`AppStore.mergedOrchestraScope`).
- **The grant is applied before the worker resumes.** `coordinator.reply` resumes the parked
  continuation and the worker's next move is usually to retry the refused edit, so granting after
  replying would race it against a stale map. A reply that grants also appends
  `orchestraScopeBriefing` of the worker's *full* new scope, in the wording it was briefed with —
  otherwise the worker has no way to learn what it now holds.
- **A settled worker is refused.** Scopes are cleared when the run task ends (§11.3), so a change
  there would be a silent no-op; the denial points at re-binding with `nucleic_worker` instead.
- **A sequence step cannot change batch.** Its coordinator batch name *is* the chain name that
  `nucleic_supervise {sequenceName}` waits on. Its scope can still change.

Batch reassignment (`OrchestraWorkerCoordinator.reassign`) moves only a *running* worker, so it has
contributed to no `batchTallies` yet and the old batch's history stays true. It wakes the supervise
waiters, because losing its last runner can make the OLD batch complete — a supervisor parked in
`supervise(batch: old)` would otherwise hang on a condition that became true with no event. The
placement is persisted through `SessionController.setOrchestraBatch`, reusing a sibling's
`OrchestraBatchPlacement.id` when the name already exists so the Subagents panel (which groups on
the id) folds the row into the existing group.

This is a coordination affordance, not a privilege escalation, and so has no human approval gate:
the supervisor already holds every lock in the fan-out (§11.1) and its workers already write into
its checkout, so a grant only redistributes access the supervisor has all along — exactly like the
`files` it named at spawn time.

### 11.6 One worker, one task (2026-08-07)

**A worker chat is only ever re-bound to continue its own task.** Re-bind exists because
`OrchestraWorkerCoordinator` is torn down at the end of every supervisor turn: a worker that
outlives that turn — through a host crash, a chat restart, or simply a supervisor that came back
for its answer — has a live conversation but no live supervision channel, and passing its
`worker_id` to `nucleic_subagent` re-registers it. What it is *not* is a way to spend a worker's
accumulated context on the next piece of work. A supervisor that has read a worker's transcript is
strongly drawn to do exactly that — the worker already has the file open, already knows the
subsystem, and spawning costs a model call — and the result is one long-lived chat accreting
unrelated tasks, with the write scope, batch tally, and Subagents row of the first one.

So the task label is the worker's identity:

- **It is recorded at spawn and never rewritten.** `Session.orchestraTask` (column
  `session.orchestra_task`, migration `v41-orchestra-task`) holds the label exactly as the
  supervisor wrote it, trimmed. It is persisted rather than derived from the session title because
  the title is a display concern the user may edit, while this is a contract — and because re-bind
  exists to survive a crash, so the check has to outlive the in-memory coordinator that a crash
  destroys.
- **A re-bind must name the same task.** `AppStore.rebindOrchestraSubagent` compares the incoming
  `task` against it and denies a mismatch, quoting the original label back and pointing at spawning
  a new worker with the context it needs in its prompt. An empty label is refused for the same
  reason: it names nothing.
- **The comparison is equality under light normalization** (`AppStore.sameOrchestraTask`:
  whitespace collapsed, case folded). Whitespace and capitalization are how the *same* label gets
  retyped, so tolerating them avoids refusing a genuine recovery over a stray capital. Nothing
  fuzzier — "similar enough" matching is precisely the recycling this rule exists to stop, and a
  refusal is cheap.
- **Workers spawned before the column existed fall back to their title.** Their `orchestra_task` is
  NULL, so the gate compares `orchestraWorkerTitle(for: task)` against the stored title — the same
  label produced that title — which keeps a fan-out that was in flight across the upgrade
  recoverable.

A worker that returns stays available for a direct follow-up on that same task; that is continuing
the task, not starting another. Everything else — a new request, a follow-on decision, an event
arriving mid-run, the obvious next step in the same file — gets a newly created worker.

**Even a same-task re-bind needs a strong reason (2026-10-12).** Each re-bind appends another turn
to a chat that already holds its entire earlier task, and a worker driven toward its context limit
is compacted and does noticeably worse work. So the default follow-up — even for a broken patch or
an unclear report — is a fresh worker whose prompt carries the earlier worker's report, the files
it touched, and the failure to fix. Re-bind is reserved for resuming a task cut short by a crash or
chat restart, and for a small correction that depends on context the worker has live and the
supervisor could not restate; it is not for chaining correction after correction onto one worker.
This is prompt guidance only (`OrchestrationMode.consentPrompt` and the `nucleic_worker`
description); the mechanical gate still checks just the task label.

Mechanical enforcement can only key on task identity, so a supervisor could still pass the *same*
label with a prompt about different work. The prompt wording carries that last mile:
`OrchestrationMode.consentPrompt` and the `nucleic_subagent` tool description both state the rule,
and both say the check exists — a model that knows a mismatched label is refused spawns a new
worker rather than relabeling to slip past it.

### 11.7 Orchestra tree and unified-projection contract (2026-09-03)

The lock holder remains the supervisor (§11.1), while the projection row remains the actual
worker. The owner publishes each worker's generic `workerParentSessionID`, `workerRootSessionID`,
`dependencyParentSessionID`, `worktreePath`, `createdAt`, `parentRef` and liveness plus
Nucleic-owned Orchestra facets (HYDRANGEA_SDK_DESIGN §10). A viewer derives the supervisor tree
from the **worker** parent/root and groups it from facets; it never infers lineage from lock
ownership, a transcript tool name, or an effort sentinel.

The two ancestries are separate wire fields because they are separate graphs in the model:
`Session.parentSessionID` is the worktree/lock parent this document's §3.2 and §5 cascade operate
on, while `spawnedBySessionID`/`rootSpawnedBySessionID` are Orchestra spawn ancestry
(`Sources/NucleicCore/Session.swift:70–87`). A worker created directly under a supervisor commonly
has no worktree parent while naming that supervisor as its spawn parent
(`Sources/NucleicCore/AppStore.swift:11379–11395`). `dependencyParentSessionID` therefore carries
the §5 lineage and feeds only the dependency-tree and lock views; it is never merged into the
Workers tree, and the existing `parentSessionID` name is not reused for spawn ancestry at any
layer.

Lock state projected for a worker is resolved through the supervisor-held ledger entry but keyed
back to the worker row that is waiting/running. `sessionsWaitingForAccess` and
`deadlockedSessions` are mesh-wide derivations of the existing lock-ledger fold, not the viewer's
local `LockManager` sets (`Sources/NucleicCore/AppStore.swift:10451–10487`). Thus a remote
supervisor's Workers panel and composer surface see the same contention/deadlock state as a local
one without changing who owns or may release a lock.

`ClientMsg.releaseLocks(sessionID)` is the generic control-scope intent for the session's effective
holder scope and is gated by `canReleaseLocks`. The owner resolves worker → supervisor holder and
performs the existing mediated release/fence; the viewer never supplies paths or releases a local
look-alike. Descendant approval carriage similarly keeps `ApprovalRequest.sessionID` equal to the
worker, so answering from a supervisor projection reaches the correct blocked worker.

Older hosts without `canServeUnifiedProjection` contribute no tree or lock rows. This is a render
compatibility gate only: it does not change the lock authority, supervisor-held scope, release
fence, or worker write enforcement specified above.

### 11.8 The write-scope ledger (2026-12-10)

**Who owns which files is a structured table Nucleic keeps, not something the supervisor
remembers.** §11.2–11.5 made the per-worker `files` scope the only thing separating sibling workers,
but the only durable copy of "worker A owns X" was the supervisor's context window (rewritten by
compaction, diluted by inattention) and a private in-memory map the supervisor could not read back.
A supervisor that lost track could hand one section to two workers, and nothing noticed. The ledger
(`OrchestraWriteLedger`, a pure value type; the one live instance is `AppStore.orchestraLedger`)
replaces that map and makes every assignment go through one checked path. It changes nothing about
who holds the *locks* — still the supervisor (§11.1), never a worker.

- **Claims are required.** A dispatch (`nucleic_worker`, `nucleic_delegate_plan` task, or a re-bind)
  must carry `files` (it writes) or `read_only:true` (it doesn't). Neither is refused; both is refused.
  This closes the old hole where omitting `files` produced an unrestricted worker. A ledger row with
  nothing claimed is the read-only declaration, and `orchestraScopeDenial` refuses every write for it
  (an empty scope used to mean *unrestricted*; that now describes only a worker with no row at all).
- **Exclusive by path, explicit opt-in to share.** A claim overlapping another running worker's
  (`ConflictDetector.pathsOverlap`: a directory claim covers the files beneath it, `src` never
  matches `src2`) is refused with the owner's worker id, task and region named. Two claims coexist
  only if **both** entries set `shared:true` **and** both name a `region`; a whole-file claim cannot be
  shared. Claims only conflict within one supervisor — two fan-outs contend through the lock system.
- **One checked path.** The same check guards spawn, re-bind, `nucleic_update_worker` and the
  `files` grant on `nucleic_reply_to_worker`. The claim is reserved synchronously under a placeholder
  id *before* `createSession` suspends, so two dispatches in flight cannot both pass the check; a
  refusal creates no session. Steps of one sequence don't count against each other (they run in
  order); tasks of one batch do.
- **The supervisor takes the real lock at claim time.** Before a worker's slot or first turn, its run
  task calls `arbitrate` for the claimed paths, so the holder of record is the supervisor and the wait
  (if an outside chat holds a file) is the ordinary lock queue — inside the *worker's* run task, so the
  supervisor's dispatch call has already returned. A mid-run grant starts the same acquisition for the
  added paths. Release is unchanged (§4.4): a claim ends with the worker's run, but the lock stays
  with the supervisor until the work lands.
- **`nucleic_scope_ledger`** (supervisor only): `list` (every live worker, state, claims, and where
  each claim's lock stands — held by this chat / blocked by “X” / queued / not yet taken), `check`
  (dry run: who owns these paths), `release` (free paths from a worker's claim) and `transfer` (move
  paths between two workers in one step). A claim moves or frees whole: naming one file of a directory
  claim is refused. Only the owning supervisor may maintain its table.
- **Compaction.** The Compact-button roster carries each worker's claimed files, and the supervisor
  prompt tells it to call `list` after a summary rather than trust it. The table itself lives in the
  app, so Claude's auto-compaction cannot lose it.
- **Lifetime.** Rows are in memory only, like the scope map they replace: a row ends with its worker's
  run (including a prepared sequence step that never started) and all of a supervisor's rows end at
  turn teardown, because the fan-out does.

Limits: `region` is still advisory prose (§11.2). Eager locking means a directory claim locks the
whole directory for outside chats, so claim files unless a worker truly owns the area. The lock state
in `list` reads the local lock manager; a project whose lock authority is another device reports
"not yet taken".

---

## 12. Rollout / phasing

Each phase builds + `swift test` green before the next; commits land on
`dev` per the gated flow.

| Phase | Scope | Outcome |
| --- | --- | --- |
| **A — Parent model + target repoint** (§3) | `parentRef`/`parentSessionID`, migration `v14`, repoint integrate/unmerged/autoship to the parent | *By itself* stops most leaks and all cross-parent interference. Low risk, no new subsystem. |
| **B — `LockManager`** (§4.1–4.3, §6, §7) | Authoritative locks, all-or-nothing, demotion queue, persistence; retire the implicit machinery; rewire `arbitrate`/`lockQueueSnapshot` | Dedicated lock system; deterministic, testable. |
| **C — Release + update-on-grant** (§4.4–4.5) | Mediated `releaseAll`, `hasLanded` poll, merge-parent-in on grant + conflict pause | Closes the agent-merge leak; worktrees refresh on grant. |
| **D — Nesting end-to-end** (§5, §8) | Cascade re-target, lock migration, create-child flow, tree view, orphan UX, iOS parity | Full nested capability. |
| **E — Hydrangea-native mesh locking** (2026-07-21; HYDRANGEA_SHARDING §17) | Relocate `LockManager` → `HydrangeaLockManager`; lock ledger stream + authority fencing; the release fence over both the autoship and nvrsion release paths; lock viewer re-sourced from the ledger fold | Locks work across the mesh; release visibility gated on Hydrangea content propagation. Requires HYDRANGEA_SHARDING phases 1–3. |

Phase A is independently shippable and is the fastest path to stopping the reported leak;
B–D layer the dedicated system and nesting on top; E lifts the finished system into Hydrangea
and across the mesh.

---

## 13. Considerations / open questions

1. **Poll cost.** ✅ Resolved: **batch** per holder — one `git diff --name-only <parent> -- A B C`
   per worktree per tick — and keep the timer a slow backstop (5–10 s) since release is
   event-driven (`poll(D)` runs on every release). Negligible at dozens of locks.
2. **Squash + identical content edge.** Content-based release also fires if the parent
   *coincidentally* reaches identical content for a file. That's harmless (the lock isn't
   needed if the parent already matches), but worth noting it's "content landed," not "this
   session merged." ✅ Accepted.
3. **Update-on-grant strategy.** Decision was **merge** parent in (preserves the agent's
   commit history). A future per-project toggle could offer rebase for linear history; out of
   scope for v0. 🟡
4. **Deep trees / cascade storms.** A tall tree where the root merges could re-target many
   descendants at once. Re-target is O(children) per level and cheap (metadata + a domain
   re-check), but the tree view should debounce. 🟡 Validate at depth > 3.
5. **Tree-wide contention.** ✅ Resolved (reverses the earlier carve-out): **no two sessions in a
   tree ever edit the same file at once** — parent and child contend like any siblings; the lock
   domain is the whole root tree (§2, §2.2). If a file is being edited it is locked. Cross-subtree
   divergence (cousins editing a file in turn from different bases) still resolves at the merge
   into the shared root, never by simultaneous edits.
6. **Intent-only overlap.** Locks are file-based; the existing intent/task-text overlap
   (`ConflictDetector` with no files) stays a soft advisory prompt, not a hard lock. ✅
7. **Worktree-less sessions.** ✅ Resolved: they **participate** in locking (§3.4) — a file under
   edit is always locked, worktree or not. Their `parentRef`/`rootRef` are the branch they edit,
   so they share that tree's domain; release = commit to the branch.
```
