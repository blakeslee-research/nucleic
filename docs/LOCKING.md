# Nucleic — File Locks & Parent-Scoped Worktrees (v0)

A dedicated, explicit file-lock system for parallel sessions, scoped to each session's
**parent worktree/branch**, with all-or-nothing acquisition, a fair waiter queue, and a
release that fires on *merge-into-parent* no matter who performed the merge.

This replaces the current **implicit** lock — where a session's "lock" is an emergent
property of a live `git diff` (`AppStore.gatherActiveWork` over `SessionController.unmergedFiles`)
— with authoritative records owned by a `LockManager` actor. It also introduces **nested
worktrees** (a session whose parent is another session) and the cascade behavior that keeps
the tree consistent as work lands upward.

**Status:** design draft. Amends WORKTREE_MANAGER §1 (adds a parent pointer; "one session ↔
one worktree ↔ one branch" still holds) and §4, and RUNTIME §4 (two new tables). Git commands
are spelled out so the plumbing is reviewable; the Swift surface (§7) is the stable contract.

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
| What defines a session's "parent" (lock domain + release target)? | **Nested worktrees.** Parent = the immediate parent worktree/branch; a parent may be a project branch *or another session's branch*, forming a tree. Locks scope per parent domain. |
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
2. **A lock is scoped to a parent domain.** `domain = parentRef`. Two sessions whose parents
   differ never contend. Siblings (same parent) contend; a parent and its own child do **not**
   contend (they coordinate by merge, §5).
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

---

## 2. Domain model

### 2.1 Lock domains and the worktree tree

A **lock domain** is identified by a parent branch ref. Every session belongs to exactly one
domain — the domain of the branch it merges into. Nesting makes a session simultaneously a
*member* of its parent's domain and the *identity* of its own domain (for its children).

```
project branch: dev ───────────────────────── DOMAIN "dev"
   ├── session Q  (parentRef = dev)             member of "dev"
   └── session P  (parentRef = dev)             member of "dev"
         └── branch nucleic/P ───────────────── DOMAIN "nucleic/P"
               ├── child C1 (parentRef = nucleic/P)   member of "nucleic/P"
               └── child C2 (parentRef = nucleic/P)   member of "nucleic/P"

• Siblings contend:  Q ⇄ P  (domain "dev");  C1 ⇄ C2  (domain "nucleic/P")
• Cross-domain:      P and C1 do NOT contend — coordinated by C1 merging P in (§4.5), not locks
• Release:           a member's lock clears when its file lands in the domain's branch
• Cascade:           P merges into dev & is removed ⇒ C1,C2 re-target "nucleic/P" → "dev" (§5.2)
```

| Term | Meaning |
| --- | --- |
| **Parent ref** | The branch a session merges into / releases against. `dev` for a top-level session, `nucleic/<parent-slug>` for a nested child. |
| **Lock domain** | The set of locks + the waiter queue keyed by a parent ref. The unit of isolation. |
| **Member** | A session whose `parentRef` equals the domain's branch. Members contend with each other. |
| **Holder** | The session that currently owns a lock on a given `(domain, path)`. |
| **Waiter** | A session suspended in a domain's queue until it can acquire its delta. |
| **Delta** | The contended files a mid-work session is still waiting on (it already holds the rest). |

### 2.2 Why siblings contend but parent/child don't

Two children of `P` both editing `auth.swift` will collide when each merges into `P` — so
they coordinate through domain `nucleic/P`'s lock on `auth.swift`. But `P` editing
`auth.swift` while `C1` also edits it is **not** a lock relationship: `C1` is *built on* `P`
and reconciles by merging `P` in (§4.5), exactly as it reconciles any other parent advance.
Modeling that as a lock would deadlock (P can't release until it merges up; C1 can't proceed
until P releases). Hence: **locks are strictly intra-domain (sibling) coordination.**

---

## 3. The parent pointer (data-model change)

### 3.1 `Session` gains two fields

`Session` (`Sources/NucleicCore/Session.swift`) currently stores its own `branch` and the
fork commit `baseSHA`, but **never the parent branch**. Add:

```swift
/// The branch this session merges into and releases its locks against — its lock
/// domain (LOCKING §2). A project branch (e.g. "dev") for a top-level session, or a
/// parent session's branch ("nucleic/<slug>") for a nested child. nil for a
/// worktree-less session (it edits the parent checkout directly; LOCKING §3.4).
public var parentRef: String?

/// Set when `parentRef` is another session's branch — the parent session's id. Drives
/// the dependency tree and cascade (LOCKING §5). nil when the parent is a project branch.
public var parentSessionID: SessionID?
```

### 3.2 `createSession` records the parent

In `AppStore.createSession` the base is already resolved
(`let resolvedBase = base ?? project.defaultBranch`). Record it as the parent, and detect a
session parent:

```swift
let parentSessionID = controllers.first { id, _ in
    // resolvedBase names a live session's branch ⇒ this is a nested child
    await controllers[id]?.snapshot.session.branch == resolvedBase.value
}?.key
let session = Session(
    …,
    branch: worktree?.branch ?? resolvedBase.value,
    baseSHA: worktree?.baseSHA,
    parentRef: useWorktree ? resolvedBase.value : nil,
    parentSessionID: parentSessionID,
    …)
```

*(The detection scan is illustrative; the implementation resolves it without an actor-hop per
controller — e.g. a `branch → SessionID` index maintained alongside `controllers`.)*

### 3.3 Repoint merge / unmerged / autoship targets to the parent

Three call sites are hardcoded to `project.defaultBranch` and must use the session's parent
(falling back to `defaultBranch` when `parentRef` is nil):

| Call site | Today | Change |
| --- | --- | --- |
| `SessionController.integrate` | `into: project.defaultBranch` | `into: GitRef(parentRef) ?? project.defaultBranch` |
| `SessionController.unmergedFiles` | `into: project.defaultBranch` | same |
| `AppStore.shipIfCompleted` (autoship enqueue) | `target: project.defaultBranch` | `target: parentRef ?? project.defaultBranch` |
| `AppStore.shipTargetLabel` (note text) | `project.defaultBranch.value` | `parentRef ?? …` |

This single repoint fixes root-cause #2 (§0.2): release now points at each session's real
parent, and cross-parent interference disappears because the diff/lock target is the parent,
not a shared default.

### 3.4 Worktree-less sessions are out of scope

A session created with `useWorktree: false` edits the project's main checkout directly (no
branch isolation). It has no `parentRef` and participates in no lock domain — it *is* a
checkout, not a borrower. Locks apply only to worktree-backed sessions.

### 3.5 Migration `v14-parent-refs`

```sql
ALTER TABLE session ADD COLUMN parent_ref TEXT;
ALTER TABLE session ADD COLUMN parent_session_id TEXT;
```

Backfill is unnecessary for correctness (a nil `parentRef` falls back to `defaultBranch`,
preserving today's behavior), but a one-time pass may set `parent_ref = <project.default_branch>`
for existing worktree sessions so the UI shows a parent immediately. `SessionRow` /
`SessionRow.toSession()` (`Persistence/GRDBMetadataStore.swift`) gain the two columns.

---

## 4. `LockManager` — the dedicated system

A new `actor LockManager` (`Sources/NucleicCore/LockManager.swift`) owns all lock state. It is
decoupled from git/session internals via **injected collaborators** (the same pattern as
`MergeQueue.setIntegrator`), so it is unit-testable with fakes:

```swift
public actor LockManager {
    /// Resolve a session's lock context (worktree path, branch, current parent domain).
    var context: (@Sendable (SessionID) async -> LockContext?)?
    /// Update-on-grant: `git merge <parentRef>` into the session's worktree (LOCKING §4.5).
    var updateWorktree: (@Sendable (SessionID) async -> UpdateResult)?
    /// Release detector: has `path` landed in the session's parent? (LOCKING §4.4)
    var hasLanded: (@Sendable (_ session: SessionID, _ path: String) async -> Bool)?
}

public struct LockContext: Sendable { let worktree: String; let branch: String; let domain: LockDomain }
public struct LockDomain: Hashable, Sendable { let ref: String }   // value = parent branch ref
public enum UpdateResult: Sendable { case clean; case conflicted([String]); case failed(String) }
public enum AcquireOutcome: Sendable { case granted; case cancelled }
```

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
    reserved = {}                                    # files granted earlier in THIS pass
    for w in queues[D]  (in order):
        free = { p ∈ w.delta : held[(D,p)].holder ∈ {nil} and p ∉ reserved }
        if free == w.delta:                          # readiness, not position, gates the grant
            for p in w.delta: held[(D,p)] = (w.session, now); reserved ∪= w.delta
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

### 4.4 Release — mediated + git-ancestry poll

A lock releases when its file's work has **landed in the parent**, by any path:

1. **Mediated (immediate).** When Nucleic performs the merge, release on success. In
   `AppStore.handleShipUpdate` the `.merged` case calls `lockManager.releaseAll(session)`
   instead of `forceReleaseLocks` — **after** `integrate` returns `.clean` (so a lock is never
   released before the merge fully completes). A future Nucleic-initiated manual merge does the
   same.
2. **Detected (backstop poll).** For each held lock `(D, path)` whose holder is `S`, the poll
   asks `hasLanded(S, path)`:

   ```
   hasLanded(S, path)  ≡  `git diff --quiet <S.parentRef> -- <path>`  in S.worktree   # exit 0 ⇒ landed
   ```

   The worktree's content for `path` matches the parent ⇒ the work is reflected upstream ⇒
   release. This is **per-file and content-based**, which is exactly why it is robust where
   the old footprint was not:
   - Works for **merge, squash, and rebase** (content lands regardless of commit ancestry).
   - Detects **agent-performed and user-performed merges** — the core leak — because it never
     depended on `forceReleaseLocks` firing.
   - **Untracked/dirty residue can't pin it:** only the locked `path` is checked, so a stray
     untracked file elsewhere is irrelevant (root-cause #3, §0.2).
   - A **bare commit** that hasn't merged still differs from the parent ⇒ lock retained
     (invariant 4).

   *Active* uncommitted edits to a locked file also still differ from the parent ⇒ the session
   legitimately keeps holding its own in-flight file (this is "active work," not "residue").

3. **Lifecycle.** A terminal or archived holder releases everything (`releaseAll`), preserving
   today's behavior that "a finished/put-away session holds nothing."
4. **Manual.** The "Release File Locks" button calls `releaseAll(openSessionID)` — kept as the
   escape hatch.

Each release calls `poll(D)` so blocked waiters are granted immediately, not on the next tick.

### 4.5 Update-on-grant — merge parent in; pause on conflict

`grant(S)` does **not** resume the agent until its worktree reflects the parent's latest:

```
grant(S):
    result = updateWorktree(S)          ≡  `git merge <S.parentRef>` in S.worktree
    switch result:
        case .clean:        resume S with .granted        # agent now sees latest parent content
        case .conflicted:   keep S's locks; mark S .updateConflict (paused); surface to user
        case .failed:       keep S's locks; mark S errored; surface to user
```

- **Clean** is the common path (the lock guaranteed no *sibling* touched these files; the
  parent may still have advanced via the parent session or unrelated files).
- **Conflict** is surfaced like an autoship conflict (a transcript note + a sidebar
  "needs attention" affordance, reusing the `autoShipFailed` UX vocabulary) and the session is
  **paused holding its lock** — it does not proceed and does not release until the human (or a
  follow-up agent turn) resolves it. This satisfies "once a session receives the lock, update
  its worktree to capture/propagate changes," with a safe failure mode.
- A session that acquires with *no waiting* (its files were immediately free) still runs
  update-on-grant **iff** the parent advanced past the worktree's last sync (cheap no-op
  otherwise), so a freshly-granted session is never working against a stale parent.

### 4.6 Backward-compatible agent surface

The agent-facing contract is unchanged. `AppStore.arbitrate(sessionID:task:files:)` — invoked
by the `check_conflict` MCP tool and by edit interception — becomes a thin wrapper:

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
        oldD = LockDomain(P.branch)
        newD = LockDomain(G.ref)
        C.parentRef       = G.ref
        C.parentSessionID = G.sessionID              # nil if G is a project branch
        lockManager.retarget(C, from: oldD, to: newD)   # §5.3
        note(C, "parent ‘\(P.title)’ landed — now based on \(G.ref)")
```

If `P` was top-level (`G` is a project branch), children re-target to that branch — the tree
collapses toward the root as work lands. Cascade is recursive only in the sense that each level
re-targets to *its* grandparent when *its* parent lands; a single merge re-targets one level.

### 5.3 Lock migration on re-target

`retarget(C, from: oldD, to: newD)` moves `C`'s state between domains and re-checks contention
in the new domain:

```
retarget(C, oldD, newD):
    files = heldBySession[C] in oldD
    move C out of any queue in oldD
    free, contended = partition(files) by held[(newD, p)].holder ∉ {nil, C}
    for p in free:       held[(newD,p)] = (C, now)          # carry the lock across
    drop held[(oldD,*)] for C
    if contended nonempty:                                  # hold-edited-queue-for-delta (§4.2)
        enqueue Waiter(C, newD, delta: contended)
        (C keeps `free`; pauses for the contended delta)
    poll(newD)
```

Because re-target uses the same hold-edited-queue-for-delta rule, a child that collides with a
*new* sibling in the grandparent domain keeps its already-edited files and only queues for the
overlap — never losing work.

### 5.4 Orphan handling

Startup reconciliation (extends WORKTREE_MANAGER §8) and live checks:
- A child whose `parentSessionID` no longer resolves (parent record gone without a clean
  cascade — e.g. a crash mid-merge) is re-targeted to the nearest surviving ancestor, or to
  `project.defaultBranch` if none survive, and flagged in the UI.
- A child whose `parentRef` branch no longer exists in `git` is likewise re-pointed to
  `defaultBranch` and flagged.
- The dependency tree view (§8) renders orphans distinctly until resolved.

---

## 6. Persistence & schema (RUNTIME §4)

Lock ownership and queue order are scheduler state that is **not** reconstructable from git
alone (git can tell you what's landed, not who was next in line). They persist.

### 6.1 Migration `v15-locks`

```sql
CREATE TABLE file_lock (
  domain            TEXT NOT NULL,        -- parent branch ref
  path              TEXT NOT NULL,        -- repo-relative, normalized
  holder_session_id TEXT NOT NULL,
  acquired_at       DATETIME NOT NULL,
  PRIMARY KEY (domain, path)
);
CREATE INDEX idx_file_lock_holder ON file_lock(holder_session_id);

CREATE TABLE lock_waiter (
  domain         TEXT NOT NULL,
  session_id     TEXT NOT NULL,
  delta          TEXT NOT NULL,           -- JSON array of paths still awaited
  position       INTEGER NOT NULL,        -- queue order within the domain
  enqueued_at    DATETIME NOT NULL,
  PRIMARY KEY (domain, session_id)
);
CREATE INDEX idx_lock_waiter_order ON lock_waiter(domain, position);
```

`CheckedContinuation`s are transient — a waiter row records *that* a session is queued and
where; on launch the session's next `check_conflict`/edit re-suspends against the restored
queue position. (Equivalently: queued agents re-issue their acquire on resume and the manager
honors the persisted order.)

### 6.2 Reconciliation on launch (extends WORKTREE_MANAGER §8)

1. Drop `file_lock` rows whose `holder_session_id` is terminal/archived/absent.
2. Drop rows whose `path` has already landed (`hasLanded` true) — work that merged while the
   app was down.
3. Drop `lock_waiter` rows for gone sessions; renumber `position` per domain to be dense.
4. Rebuild the in-memory `held` / `queues` / `heldBySession` from the surviving rows.
5. `poll(D)` every domain once, so anything unblocked during downtime is granted.

---

## 7. Swift surface (the stable contract)

```swift
public actor LockManager {
    // Wiring (set once by AppStore, mirrors MergeQueue.setIntegrator).
    public func setCollaborators(
        context: @escaping @Sendable (SessionID) async -> LockContext?,
        updateWorktree: @escaping @Sendable (SessionID) async -> UpdateResult,
        hasLanded: @escaping @Sendable (SessionID, String) async -> Bool)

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
  sidebar "needs attention") for `.updateConflict`; offer "resolve in worktree" or "hand to a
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
| Session archived / finished / interrupted | Released (all) | Lifecycle |
| "Release File Locks" pressed | Released (all) | Manual |

---

## 10. Test matrix

Built on the existing hermetic git-temp-repo harness (`AppStoreTests`, `AutoshipMergeTests`,
`MergeQueueTests`, `ConflictDetectorTests`). New: `LockManagerTests`, `NestedWorktreeTests`.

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
| 12 | Update-on-grant conflict | Conflicting parent advance → lock held, session paused, surfaced |
| 13 | Cascade re-target | Parent merges → child's `parentRef`/domain rewritten to grandparent |
| 14 | Lock migration on re-target | Child's held locks carried to grandparent domain; contended delta queued |
| 15 | Persistence/reconcile | Locks + queue survive restart; landed-during-downtime locks reaped; order preserved |
| 16 | Orphan | Parent vanished → child re-targeted to nearest ancestor / default, flagged |

---

## 11. Rollout / phasing

Each phase builds + `swift test --build-system native` green before the next; commits land on
`dev` per the gated flow.

| Phase | Scope | Outcome |
| --- | --- | --- |
| **A — Parent model + target repoint** (§3) | `parentRef`/`parentSessionID`, migration `v14`, repoint integrate/unmerged/autoship to the parent | *By itself* stops most leaks and all cross-parent interference. Low risk, no new subsystem. |
| **B — `LockManager`** (§4.1–4.3, §6, §7) | Authoritative locks, all-or-nothing, demotion queue, persistence; retire the implicit machinery; rewire `arbitrate`/`lockQueueSnapshot` | Dedicated lock system; deterministic, testable. |
| **C — Release + update-on-grant** (§4.4–4.5) | Mediated `releaseAll`, `hasLanded` poll, merge-parent-in on grant + conflict pause | Closes the agent-merge leak; worktrees refresh on grant. |
| **D — Nesting end-to-end** (§5, §8) | Cascade re-target, lock migration, create-child flow, tree view, orphan UX, iOS parity | Full nested capability. |

Phase A is independently shippable and is the fastest path to stopping the reported leak;
B–D layer the dedicated system and nesting on top.

---

## 12. Considerations / open questions

1. **Poll cost.** `hasLanded` is one `git diff --quiet -- <path>` per held lock per backstop
   tick. With release now event-driven (a merge calls `poll(D)` directly), the timer can be
   slow (5–10 s) and batched per worktree (`git diff --quiet <parent> -- A B C`). 🟡 Confirm the
   batching keeps it negligible at ~dozens of locks.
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
5. **Cross-domain same-file awareness.** By design a parent and child editing the same file
   don't contend (§2.2); the collision surfaces at the child's update-on-grant or final merge.
   Confirm that's the desired ergonomics vs. an *advisory* (non-blocking) cross-domain hint in
   the UI. 🟡
6. **Intent-only overlap.** Locks are file-based; the existing intent/task-text overlap
   (`ConflictDetector` with no files) stays a soft advisory prompt, not a hard lock. ✅
7. **Worktree-less sessions.** Out of the lock model entirely (§3.4); a project that runs
   agents directly on `dev` gets no arbitration. ✅ Accepted for v0.
```