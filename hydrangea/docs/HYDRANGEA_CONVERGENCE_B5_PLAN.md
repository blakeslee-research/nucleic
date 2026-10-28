# Hydrangea B5: Live state streaming (LiveProjectConvergence phases 2–5 in the SDK)

Status: **waves 1–5 landed, uncommitted, 2026-10-16** (§7, "Wave 1 as built" through "Wave 5 as
built": L1, root lanes in the app and rolling checkpoints closed in wave 5). Still open: the
Standby Mac picker, A3 and DOC (§7, "Still open after wave 5"). It is the
implementation plan for item B5 of
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md):

> Live state streaming. Move LiveProjectConvergence into the SDK and finish its phases 2–5.
> Phase 5's per-chat worktree lanes are the standby's live copy, and leases (C5) use them too.
> Stream transcript mirrors and step checkpoints to the standby continuously instead of on the
> 90 s reconcile tick.

B6 (warm standby) builds directly on this. B6 chooses the standby, holds the prepared workspace
image and the pre-spawned backend, and drives promotion (a compare-and-set claim of generation+1,
then `resume(at:)`). **B5 supplies everything B6 promotes from:**
- the live lane;
- the live transcript mirror;
- the latest step checkpoint;
- the adoption step that turns a lane into the session's worktree;
- the presence evidence that makes a standby an election member.

**Approved phases** (the LiveProjectConvergence feature record, owner decisions 2026-10-03):
1. follow-the-lane;
2. watcher-triggered capture with eager head push;
3. a sealed delta op stream, plus an applier with echo suppression and checkpoints;
4. implicit device-user locks and an "applied to checkout" lock gate;
5. chat worktree lanes on the op stream;
6. catch-up, divergence backup, status UI, and `docs/LIVE_PROJECT_CONVERGENCE.md`.

B5 owns phases 2–5. Phase 6's document is task DOC in §7. Its status UI is not a B5 deliverable.

Ground rules, all already in force:
- **SDK code lives only under `hydrangea/`.** The Phase 8 cutover has landed, so there are no app
  twins and no mirror pairs to keep in step. `Sources/NucleicCore/Hydrangea/` no longer exists;
  `HydrangeaService`, `HydrangeaRestore` and the shard store are SDK-only.
- **Wire changes follow the additive recipe** in
  [HYDRANGEA_RUNNER §11.4](HYDRANGEA_RUNNER.md) (`hydrangea/docs/HYDRANGEA_RUNNER.md:911`). Unlike B1,
  B5 adds new discriminators, so it **does** add vectors to both ABI corpora (§4).
- **The purity gate applies** ([SDK_DESIGN §10.9](HYDRANGEA_SDK_DESIGN.md#109-hydrangea-purity-gate),
  `tools/hydrangea-purity/check.py`). It is a vocabulary lint, so:
  - no SDK identifier or literal may say `autoship`, `orchestra`, `nvrsion`, `shipBranch`, …;
  - phase 1's "Done/merge capture pokes" become generic node verbs (`noteIntegrationLanded`,
    `noteSessionSettled`).

  The portability rule comes from R1, as in B1: `HydrangeaProtocol`, `HydrangeaConvergence` and
  `HydrangeaNode` must build and test on Linux, so OS file watching lives in
  `HydrangeaHostSensing` (§2.1).
- **One clock.** Every debounce, keepalive, stall and lag timer in this plan reads the node's
  injected `HydrangeaNodeClock`, so the §6 drills run on virtual time.

---

## 1. What exists today (survey, 2026-10-13)

### 1.1 Phase 1 ("follow the lane"), in the app

Phase 1 landed 2026-10-03. Its Git rules and its loop are **app code**. Its storage operations are
SDK code.

**The loop** is `Sources/NucleicCore/AppStore+ProjectConvergence.swift`:
- `startProjectConvergencePolling` (`:24`) runs `runProjectConvergencePass` every
  `projectConvergenceInterval` = **2 s** (`:21`). It starts at launch from
  `startAutoArchivePolling()`, and its handle is `AppStore.projectConvergenceTask`
  (`AppStore.swift:17166`, started at `:17182`).
- `convergeProject` (`:47`) visits the project's own namespace plus the origin namespace a
  materialized copy is bound to (`hydrangeaNamespaceBindings`). For each namespace it:
  1. asks the durability port for every other writer's validated pin (`followablePins`);
  2. skips pins already applied (`projectConvergenceApplied[key] == history/rootCheckout manifest IDs`);
  3. applies each remaining pin under the project's **integration writer lease** (`followPin`, `:143`).
- The root checkout's uncommitted state follows only the binding's `sourceDeviceID` (`rootSource`,
  `:57`). An origin, which has no binding, follows refs only.
- `convergeBeforeIntegration` (`:102`) is phase 1's mesh ref lease hook (MeshRefLease). With the
  lease held, a merge waits up to 120 s (`integrationConvergenceTimeout`) until the local target
  branch contains every writer's tip. It blocks only when strictly behind.
- Logging is on change only (`logProjectConvergence`, `:194`).

**The Git half** is `Sources/NucleicCore/Convergence/ProjectConvergenceFollower.swift`. It is a
pure struct over the app's `GitRunner`, tested against real git in
`Tests/NucleicCoreTests/ProjectConvergenceFollowerTests.swift`.
- **Refs** (`followRef`, `:87`):
  - refs only fast-forward, by compare-and-swap `update-ref`, or by `merge --ff-only` for the
    root's own branch;
  - a divergence is parked under `refs/nucleic/convergence/incoming/<writer>/<branch>`;
  - a branch checked out in a chat worktree is never moved.
- **Root replay** (`replayRoot`, `:117`):
  1. builds the local state (untracked files included, ignored files excluded) as a tree in a
     scratch `GIT_INDEX_FILE`;
  2. backs up local work under `refs/nucleic/convergence/backup/<ts>-<sha>` when that tree differs
     from HEAD, from the last applied marker and from the target;
  3. runs `read-tree -u -m <localTree> <writerTree>`, then restores the writer's index tree;
  4. records `refs/nucleic/convergence/applied/<writer>`, so a relaunch does not mistake the last
     replay for local edits.

**The SDK half:**
- `HydrangeaService.followablePins` (`hydrangea/Sources/HydrangeaCore/HydrangeaService.swift:1936`)
  and `foreignProjectPin` (`:1959`). The history lane may run ahead of the root lane.
- `checkoutHolderDecision` (`:2981`) upgrades `.notAssigned`/`.replica` to `.pinned` for every
  writer's lanes of a materialized project, so holders actually receive the shards.
- `HydrangeaProjectMaterialization.applyFollowedPinObjects` (`HydrangeaProjectMaterialization.swift:1088`)
  indexes a pin's objects without touching the working tree.
- The port wrappers `HydrangeaNodeDurabilityPort.followablePins` / `applyFollowedPinObjects`
  (`hydrangea/Sources/HydrangeaNode/Durability/HydrangeaDurabilityRuntime.swift:798`, `:815`).

**What phase 1 does not do.**
- **Latency** is the writer's capture cadence plus 2 s. `HydrangeaCadence.baseInterval` is
  **20 s** for a dirty session or project, backing off to 120 s
  (`hydrangea/Sources/HydrangeaCore/HydrangeaCadence.swift:8–9`).
- Shards reach holders through the head announce (`HydrangeaService.announceHead`, `:2761` →
  `hydrangeaHeadAdvanced`). The node's **90 s** `periodicHydrangeaReconcile` is the floor
  (`HydrangeaClientLifecycle.swift:326–334`).
- Chat worktrees are not followed at all. Another host has a chat's files only as shards, until a
  transfer or resuscitation restores them.

### 1.2 The transcript mirror and its catch-up path

The mirror is SDK code in `hydrangea/Sources/HydrangeaMirror/`.

**The store.** `TranscriptMirrorStore` keeps a verbatim JSONL copy per session at
`<root>/<sourceDeviceID>/<sessionID>/transcript.jsonl`.
- `append` (`:102`) writes only the contiguous run after `heldSeq` and stops at the first gap.
- `truncate` handles reverts.

**The coordinator.** `TranscriptSyncCoordinator.sync` (`TranscriptSyncCoordinator.swift:88`)
compares `heldSeq` against each peer session's advertised `lastSeq` and `revertEpoch`. It then
heals or backfills through `fetchTranscript`. It tries the owner first, then any direct holder,
with at most 3 fetches at once.

**The policy.** `HydrangeaMirrorPolicy` (`hydrangea/Sources/HydrangeaNode/Client/HydrangeaMirrorPolicy.swift`)
runs the coordinator on two triggers:
1. **On presence.** `submitPresenceMirror` (`HydrangeaClientLifecycle.swift:~638`) reconciles
   whenever `HydrangeaMirrorPresenceKey` changes; that key includes each session's `lastSeq`.
   The owner deliberately suppresses pure `lastSeq` drift in its broadcasts (`AppStore.swift:~13372`),
   so a busy turn's mirror can lag until the next status change.
2. **On the tick.** The **90 s** ticker (`tick: .seconds(90)`, `:25`) is the floor.

Proactive backfill is restricted to LAN/Tailnet peers (`directCandidates`). The relay is never
used for it.

**There is no notion of a standby.** Every Mac mirrors every active session it can reach, at
presence-or-90-s freshness.

### 1.3 Step checkpoints today (A4, B2)

`AgentStepCheckpoint` (`hydrangea/Sources/HydrangeaProtocol/AgentStepCheckpoint.swift`) is a
versioned v1 DTO with its own corpus, `hydrangea/fixtures/runtime-checkpoint/v1` (4 files, pinned).
- **Its `Boundary` enum is closed at version 1** (`:143`):
  - `claudeDeferMarker` (the record a PreToolUse `defer` writes);
  - `codexFunctionCallOutput` (the rollout record landing).
- **A checkpoint exists only on demand.** `SessionController.pauseForHandoff`
  (`Sources/NucleicCore/SessionController.swift:3606`) produces one through
  `AgentBackend.pauseAtNextStep`, and only for B2's move.
- Step markers (`AgentEvent` `stepStarted`/`stepCompleted`) do reach the transcript, and
  therefore the mirror. They are gated by `WireClientCapabilities.canReceiveStepEvents` and
  downconverted at the same seq for older clients.
- Both backends' `stepBoundaries` flags default **off** until B2's real-CLI end-to-end.

### 1.4 What B4's election reads today

`HydrangeaResuscitationMonitor.electedMember`
(`hydrangea/Sources/HydrangeaNode/Resuscitation/HydrangeaResuscitationMonitor.swift:226`) filters
members on `canResuscitate && holdsProject && mirrorComplete && relayReachable`. It prefers
`designatedBackup`, then `newestDurableSnapshotReplica`, then device ID.

The app builds the members in `AppStore.automaticFailoverObservations`
(`Sources/NucleicCore/AppStore+Evacuation.swift:~408`):
- **The only member is the local Mac.** "A peer's mirror coverage is not advertised yet (B6), so
  counting a peer would elect a winner that cannot restore."
- **`mirrorComplete`** means `resuscitationEligibility(candidate) == .eligible`
  (`AppStore.swift:26666`). That holds when:
  - the local mirror's `heldSeq` reaches the ledger's last stamped `summary.lastSeq`, at a
    matching revert epoch;
  - the project is present here;
  - the project is not opted out.
- **`newestDurableSnapshotReplica`** is never set (always `false`).
- **`designatedBackupDeviceID`** is never set by the app.
- **`standbyCovered`** is hard-coded `false`, so every automatic failover takes the 45 s fallback
  debounce, not the 3 s one (`:307`).

So two surviving Macs can both rebuild the same session; the owner fence settles it.

### 1.5 B1's refuge ranking (what B6 reuses)

`MeshDispatchScorer.evacuationTargets`
(`hydrangea/Sources/HydrangeaProtocol/Sync/MeshDispatch+Evacuation.swift:61`) ranks hosts that pass
these hard filters:
- reachable, and `canReceiveSessionTransfer`;
- already holding the project;
- passing every shared gate in `commonMisses`.

It then prefers, in order:
1. the user's preferred refuges;
2. steady power (AC or always on);
3. shard residency;
4. outside `avoidFailureDomain`;
5. lower load;
6. host ID.

B6's standby choice is this ranking with three changes:
- an extra hard filter, `canFollowLanes` (§4.2);
- `avoidFailureDomain` set to the owner's own domain;
- an RTT term before load.

B5 does not choose standbys (§5.4).

---

## 2. The SDK home and the port boundary

### 2.1 A new target, `HydrangeaConvergence` (not `HydrangeaContinuity`)

`HydrangeaContinuity` depends only on `HydrangeaProtocol`, and `HydrangeaMesh` depends on it.
Convergence needs git (`HydrangeaCore.GitRunner`), the chunker, sealing and the restore code, all
of which live in `HydrangeaCore`. Putting it in Continuity would pull `HydrangeaCore` under the mesh
through a target that is meant to be protocol-level.

**New target:**

```swift
let hydrangeaConvergenceTarget: Target = .target(
    name: "HydrangeaConvergence",
    dependencies: ["HydrangeaProtocol", "HydrangeaCore"])
// HydrangeaNode gains "HydrangeaConvergence"; nothing else depends on it.
// Test target: HydrangeaConvergenceTests (real git, Linux).
```

| Lives in | What |
|---|---|
| `HydrangeaProtocol/Convergence/` | Wire DTOs (§4.1), `HydrangeaStandbyCoverage`, `HydrangeaTreeChange` and the `HydrangeaTreeChangeSource` protocol (pure value types, like B1's `HydrangeaHostConditionSource`) |
| `HydrangeaConvergence` | `ProjectConvergenceFollower` (moved, on `HydrangeaCore.GitRunner`, whose `run`/`checked(_:in:env:)` signatures match the app's); the lane model, plaintext op codec and sealing; the capturer (tree diff → ops, CDC); the op log; the applier (chunk cache, undo journal, echo suppression); `HydrangeaLaneAdoption` |
| `HydrangeaNode/Convergence/` | `HydrangeaNodeConvergence`: the follow loop that replaces the app's 2 s loop; watcher-triggered capture; lane follow server and client; the standby registry; the `standbyCoverage` presence overlay; the mirror-policy exclusion; the B4 evidence helper |
| `HydrangeaMesh` | `ConnectionHandler` and `PeerClient` arms for the three new verbs, with a defaulted `SyncHostBridge` hook |
| `HydrangeaHostSensing` | `DarwinFSEventsTreeChangeSource` and `LinuxInotifyTreeChangeSource`, which the host builds and hands to the node (B1 §1.3 precedent; the node never touches the OS) |

**One visibility change.** `HydrangeaChunker` (`hydrangea/Sources/HydrangeaCore/HydrangeaPayload.swift:149`)
is currently internal. It becomes `package`, so the lane capturer cuts with exactly the D24
parameters. The chunker's golden vectors are untouched.

### 2.2 What the app supplies: `HydrangeaConvergenceHostDelegate`

This is a node-defined port that the app implements, in the pattern of
`HydrangeaStepHandoffDelegate`. It uses only generic vocabulary.

```swift
public protocol HydrangeaConvergenceHostDelegate: Sendable {
    /// Projects this host holds as a checkout: root path, local UUID, bound source namespaces and
    /// the root's designated source writer (phase 1's `rootSource`).
    func convergenceProjects() async -> [HydrangeaConvergenceProject]
    /// The live worktree of a session this host owns, or nil (no worktree, archived, moving).
    func sessionWorktree(_ id: SessionID) async -> HydrangeaSessionWorktree?   // path, branch, projectUUID
    /// Where the backend keeps its native resume file for `id`, and its current byte length.
    /// Claude: the JSONL under the CLI's projects dir; Codex: the rollout under CODEX_HOME.
    func nativeTranscript(_ id: SessionID) async -> HydrangeaNativeTranscriptLocation?
    /// Where a followed session's lane may live on this host (same filesystem as the project's
    /// worktree base, so adoption is a rename), and where the session's worktree would go if it
    /// arrived here (the transfer destination's own rule).
    func laneCheckoutPath(project: UUID, session: SessionID) async -> String?
    func adoptionWorktreePath(project: UUID, session: SessionID) async -> String?
    /// Where a promoted session's native file must be placed for `resume(at:)`.
    func nativeTranscriptPlacement(_ id: SessionID, backend: BackendID) async -> URL?
}
```

**What the node calls git through:** `HydrangeaCore.GitRunner`, in the paths the delegate returns.
The app no longer runs convergence git itself.

**The integration writer lease:**
- **No new port.** The node already owns `projectMutationFence`, which is the fence phase 1 takes.
- `withProjectWriterLease` (MeshRefLease) keeps calling `convergeBeforeIntegration`. Only its body
  moves: it becomes
  `node.convergeBeforeIntegration(projectUUID:branch:timeout:)`, with the same strictly-behind
  rule.

**App → node notifications** (replacing the phase-1 capture pokes):
- `noteSessionSettled(_:)`, from Done and archive;
- `noteIntegrationLanded(projectUUID:branch:)`, from a landed merge;
- `noteStepCheckpoint(_:)` (§3.5).

**The watcher:**
- `Configuration.treeChangeSource: (any HydrangeaTreeChangeSource)?`. The app passes the Darwin
  source and `nucleicd` passes the Linux one.
- **With no source**, the node falls back to a 2 s `git status --porcelain=v2 -uall` scan of each
  watched tree. This is also what the drills and tests use.

### 2.3 What stays app-side

- the Settings UI (the standby picker; §5.4);
- the session row;
- the controller's rolling-checkpoint producer (it reads backend state);
- the worktree sweeper exemption for lane directories;
- the iOS handle-or-inert arms.

The Darwin FSEvents source is SDK code in `HydrangeaHostSensing`, not app code. The existing
`FilesViewProducer` (`Sources/NucleicCore/LiveViews/FilesViewProducer.swift:350`) uses a
per-directory `DispatchSource`, which does not scale to a tree, so it is not reused.

---

## 3. Phases 2–5 as deliverables

### 3.1 Phase 2: watcher-triggered capture with eager head push

**Owner side.**
- The node subscribes the tree-change source to two kinds of path:
  - every project root this host writes;
  - every live session worktree it owns.
- Events are filtered:
  - `.git/` is dropped;
  - gitignored paths are dropped, using a cached `git check-ignore --stdin` matcher that is
    rebuilt whenever a `.gitignore` or `info/exclude` changes.
- **Debounce: 150 ms quiet, 1 s maximum batch latency.** A settled batch calls a new
  `HydrangeaService.captureNow(project:session:)`.
  - This is the same capture as the cadence tick, so admission, budget and two-head publication
    are unchanged. It simply runs outside the tick.
  - The 20 s cadence stays as the floor for hosts with no source.
- **Rate limit.** Per stream, at most one capture in flight and one per 2 s. A burst coalesces
  into the next capture, so a 5,000-file `npm install` produces one capture, not 5,000.

**Eager head push.**
- When a head advances, the replication generation offers the new head **at once** to:
  - the stream's pinned holders, which phase 1 made every checkout holder;
  - the session's standby.
- It does not wait for the 90 s `periodicHydrangeaReconcile`, which remains the floor.
- **No wire change.** The offer is the existing `hydrangeaHeadAdvanced` plus the existing
  fetches.

**Follower side.** The phase-1 follower moves into the node, and its 2 s loop gains a trigger: a
`hydrangeaHeadAdvanced` for a followed writer's history or root lane runs `convergeProject` for
that project immediately. The 2 s poll stays as the floor.

**Exit:** a root edit on host A shows up in host B's root checkout within about 3 s on a LAN. The
budget is about 1 s of debounce, the capture, a push and a fetch.

### 3.2 Phase 3: the sealed delta op stream

Phase 2 still ships whole tree snapshots (thin git packs). Phase 3 sends per-file **ops**.

**What a lane is.** A *lane* is one writer's live file stream for one subject.

```swift
public enum LaneSubject: Codable, Hashable, Sendable {
    case projectRoot(projectUUID: UUID, writerDeviceID: String)   // phase 3
    case session(sessionID: SessionID)                            // phase 5; writer = the owner
}
```

**Ops.** Each op has an `opSeq`, which is dense within a lane **epoch**. The kinds are:

| Op | Meaning |
|---|---|
| `write(path, mode, size, digest, chunks)` | A regular file's full content, as an ordered list of chunk IDs. Missing chunks travel in the same batch. |
| `symlink(path, target)` | |
| `delete(path)` | |
| `rename(from, to)` | Emitted only when the watcher reports a pair and the digest is unchanged. Otherwise it is a delete plus a write. |
| `base(commit)` | The lane's HEAD moved (a commit, a checkout or a rebase). The follower applies it only once `commit` is present locally. History arrives through the existing history lane, which phase 2 pushes eagerly. |
| `nativeAppend(backendSessionID, relativePath, offset, bytes)` | Session lanes only: bytes appended to the backend's native resume file (§3.5). |
| `nativeReset(backendSessionID, relativePath)` | The native file was replaced or truncated. The follower drops its copy. |

**Scope.** It follows the root snapshot's scope: tracked, staged, unstaged and untracked files,
excluding gitignored ones and `.git/`.
- Files over `laneMaxFileBytes` (default 256 MiB) are not streamed. They are sent as
  `write(..., chunks: nil)` with the digest only, and the follower marks the lane **partial for
  that path** (§3.6 falls back to shards for it).
- The **index is not streamed.** §3.6 explains how it is rebuilt at promotion. This is an accepted
  loss: the staging state between steps is rarely load-bearing for an agent.

**Content-defined chunking.** This is per D24 (HydrangeaContentDefinedChunking).
- Files of 64 KiB or less are sent whole, as one chunk.
- Larger files are cut with **the same `HydrangeaChunker` parameters and gear table**:
  - minimum 256 KiB, target 1 MiB, maximum 2 MiB;
  - gear seed `0x6879_6472_616E_6765`.

  So an edit to a large file changes only the chunks around the edit.
- **Chunk ID** = HMAC-SHA256 of the plaintext chunk, under a lane key derived from the project key
  generation. It is keyed, so a frame never confirms content to anyone without the key.
- Lane chunks are **not shards**. They never enter the shard store, its manifests or GC, so D24's
  "store dedup identity" is unaffected.
- **The follower keeps a chunk cache**:
  - at `<durabilityRoot>/convergence/chunks/<projectUUID>/`;
  - LRU, 1 GiB per host by default (`nucleic.convergence.chunkCacheBytes`).
- **The owner tracks chunks per follower.** It keeps a bounded "sent, not evicted" set for each
  follower and sends only missing chunk bytes. A follower whose cache evicted a needed chunk names
  it in its next `laneAck.missingChunks`, and the owner resends it.

**Sealing.** A batch of ops plus its new chunk bytes is one plaintext record, sealed with the
project key (current key generation) in the existing sealed-v2 envelope (`canOpenSealedV2`).
- A host that cannot open that key generation cannot follow the lane.
- Presence already publishes `decryptableProjectKeyGenerations`, which B6 filters on.

**Capture (the owner).**
- `HydrangeaLaneCapturer` keeps a **shadow** of the lane: path → (size, mtime, digest, chunk IDs).
- Each watcher batch re-reads the changed paths only, and emits ops for real differences.
- **Without a watcher**, it diffs the whole tree on the 2 s scan. Size and mtime are checked first;
  a file is hashed only when they differ.
- **The op log** is an in-memory ring per lane: 4,096 ops or 64 MiB of chunk payload, whichever
  comes first.
- **A new epoch** starts when:
  - the process starts;
  - the owner generation changes;
  - the ring is reset.

**Checkpoints.** A *lane checkpoint* is `(epoch, opSeq) → a Hydrangea worktreeSnapshot head`.
- The owner forces a capture (§3.1's `captureNow`) when any of these happens:
  - a follower attaches behind the ring;
  - every 2,000 ops;
  - on `noteSessionSettled`.
- The checkpoint records the head's manifest ID with the `opSeq` it covers.
- **Durability still comes only from the existing worktreeSnapshot chain.** There is no new
  `HydrangeaStreamKind`, the frozen manifest schema is untouched, and restore, replication and GC
  are unchanged.

**Apply (the follower).** `HydrangeaLaneApplier` writes through a temp-file-and-rename per path,
in `opSeq` order.
- It never applies past a `base(commit)` whose commit is missing; it fetches the history shards
  first, through the existing fetch.
- It acks `appliedOpSeq`.
- **Catch-up** happens when a follower attaches with a cursor that is behind the ring, at another
  epoch, or nil. It receives a `reset(checkpoint)`, then:
  1. if its lane tree already equals the checkpoint's worktree tree, nothing is written;
  2. otherwise it materializes the snapshot with the existing `HydrangeaRestore.materializeWorktree`;
  3. it resumes ops from the checkpoint's `opSeq`.

  Reconnect after a short partition is therefore a cursor resume, and a long one is a reset.

**Echo suppression.** This matters for root lanes, which can have several writers.
- The applier records `(path, digest)` for every write it makes.
- The local capturer drops any watcher change whose resulting digest equals the last applied
  digest for that path.
- Session lanes have one writer, and followers never watch lane directories. The one echo case is
  the promoted lane's first capture, which seeds its shadow from the lane instead of an empty tree.

**Where phase 3 runs first: root lanes between holders.**
- Each holder attaches `laneFollow(.projectRoot(project, writer))` to every directly connected
  writer of a project it holds (LAN or Tailnet, **never relay**, the mirror rule).
- **Apply rules:**
  - phase 1's rule: ops apply to the root checkout only from the root's designated source writer,
    until phase 4;
  - ops from any other writer update only that writer's parked view;
  - the backup-on-divergence rule is unchanged.
- **Phase 1's pin follow stays.** It is the catch-up path for disconnected writers and the
  verifier, and it treats a root that already matches the pin as `alreadyConverged`.

### 3.3 Phase 4: implicit device-user locks and the "applied to checkout" gate

Phase 4 lifts phase 1's single-source rule, so any writer may edit the root.

1. **Implicit locks.** A watcher change that is not an apply echo, and not inside a session
   worktree, is a *device-user* edit.
   - The node takes an implicit path lock on each changed path, in the project's lock domain, held
     by `user@<deviceID>`. This uses the existing path-lock machinery.
   - The lock is released after 60 s with no further edits to the path.
   - When the lock is already held elsewhere, the edit stays local and is captured and parked (a
     backup ref). It is never applied to the root, and the status view reports it.
2. **Applying another writer's ops.** A root applies a root-lane op from writer W only while W holds
   the path's lock (implicitly or explicitly).
3. **The "applied to checkout" gate.** A lock release carries a fence: the releaser's
   `(epoch, opSeq)` for that lane. The authority does not grant the lock to device D until D's
   `laneAck` (relayed in D's lock request) shows that fence applied.
   - This is the lock-level form of MeshRefLease's `awaitObservedRefLeaseFence`.
   - Without it, D could edit a stale copy of the path.

Phase 4 is **not** on the standby's critical path (session lanes have one writer). It is scheduled
in Wave 3 next to the standby work and does not gate the §6 drills.

### 3.4 Phase 5: per-chat worktree lanes

**On the owner, the lane is the session's own worktree.**
- The capturer watches it (§3.2) once the session has at least one follower.
- A session with no follower streams nothing, and its owner pays nothing beyond phase 2.

**On a follower, the lane is a git worktree on disk:**

```
<laneCheckoutPath>              e.g. <worktreeBase>/.lanes/<sessionID>
  ├── .git                      file → <projectRepo>/.git/worktrees/lane-<sessionID>
  └── …files…                   detached HEAD at the lane's base(commit)
<durabilityRoot>/convergence/lanes/<sessionID>/
  ├── lane.json                 subject, epoch, appliedOpSeq, base, ownerGeneration, partialPaths
  ├── undo/                     pre-images since the last step checkpoint (§3.6)
  ├── native/<relativePath>     the native resume file, appended by nativeAppend
  └── checkpoint.json           the latest step checkpoint or native cut, with its laneOpSeq
```

- The lane is created with `git worktree add --detach <lanePath> <base>` in the follower's own
  checkout of the project.
- **It must be a real worktree** for two reasons:
  - C5's lease VMs need a working `.git` link (MeshEnvironmentBalancing's lease layout mounts the
    checkout at the owner's absolute path);
  - adoption should be a rename (§3.6).
- **A detached HEAD** means phase 1's follower may fast-forward the session branch ref freely. It
  never sees the branch "checked out elsewhere".
- **Lanes are read-only to their followers.** A local change is overwritten by the next op on that
  path, and followers never capture lane directories.
- **C5's role.** C5 attaches the same lane with role `.lease` (no transcript, no checkpoints).
  Writing back from a lease is C5 phase 3's concern, not B5's.

**On the wire, it is the §4.1 follow stream with `subject: .session(id)`.** A standby also asks
for the transcript and checkpoints; a lease server asks for ops only.

**The app's worktree sweeper must ignore `.lanes/`.** Lane metadata lives under
`.git/worktrees/lane-*`, so `git worktree prune` keeps it while the directory exists. The node
removes a lane (`git worktree remove --force`) when any of these happens:
- it is unassigned;
- the session's owner generation moves past the one the lane follows (another host took over);
- the session is archived.

### 3.5 Continuous streaming to the standby

A **standby** is a lane follower with `role: .standby`. It receives four things on one stream:
- the session lane's ops (§3.2);
- the native resume file's bytes (`nativeAppend`);
- the transcript events, appended to its `TranscriptMirrorStore` with the same `append` and
  `truncate`;
- step checkpoints.

**What triggers a push: both, in a fixed order.** "Every durable step" alone leaves a long tool
call (a 10-minute build) streaming nothing. "Every N seconds" alone loses the step cut. So:

| Trigger | What goes out | Latency |
|---|---|---|
| A transcript append on the owner | Pending events (the node taps the same fan-out that feeds `HostMsg.events`) | Coalesced, at most every 50 ms |
| A watcher batch on the lane | Ops plus chunks | Within the 150 ms / 1 s debounce |
| **`stepCompleted(N)` (the durable step)** | **Step fence:** first flush every pending op and native append, then **one frame** with the checkpoint, `checkpointLaneOpSeq` and `checkpointTranscriptSeq` | Immediate |
| `noteSessionSettled` (turn end, Done) | A step fence with no checkpoint (the cut is the turn boundary) | Immediate |
| Idle | A cursor-only keepalive frame | Every 5 s |

**The step fence's invariant.** A standby accepts a checkpoint only once all of these hold:
- its lane has applied through `checkpointLaneOpSeq`;
- its mirror holds through `checkpointTranscriptSeq`;
- its native copy reaches the checkpoint's `byteLength`, with a matching `sha256`.

So a checkpoint the standby holds is always a **consistent cut**. The frame order on one
connection guarantees this without coordination.

**The rolling checkpoint.** On `stepCompleted(N)`, when `stepBoundaries` is on, the controller calls
`node.noteStepCheckpoint`. Unlike B2's pause, it does not stop the run.
- **Codex:** a v1 `AgentStepCheckpoint` with boundary `codexFunctionCallOutput(callID)`. Its
  `byteLength` is the rollout length at that record. Every step boundary is natively durable, so
  no pause is needed.
- **Claude:** v1 cannot express this. Its only boundary, `claudeDeferMarker`, exists only after a
  pause. So the owner sends a **`NativeCut`** instead, defined as:
  - `{backend, backendSessionID, relativePath, byteLength, sha256, stepIndex, lastToolCallID}`;
  - taken at hook N+1, when tool result N is flushed;
  - with no checkpoint.

  B6 resumes a Claude standby from a `NativeCut` only if the F4 follow-up spike in §8 passes, and
  that spike decides whether `AgentStepCheckpoint` gains a v2 boundary. Until then, a Claude
  standby's cut is the turn boundary. B5 still streams everything else, so the standby's lane and
  transcript are live either way.

**This replaces the 90 s tick, for covered sessions only.**
- `HydrangeaMirrorPolicy` gains `excluding(streamed: Set<SessionID>)`. A session whose standby
  stream is attached on this host is skipped by both the presence-triggered and the ticked
  reconcile, so two writers never append one mirror.
- **Stalls:** three missed keepalives (15 s) re-attach from the cursor. A stream detached for more
  than 30 s hands the session back to the coordinator.
- **Reverts:** a frame's `revert {throughSeq, revertEpoch}` runs `mirrorStore.truncate`, which is
  the live `.transcriptReverted` path.
- Every uncovered session keeps today's presence-plus-90-s behaviour.

**The owner side of the transcript.** The node's lane server serves catch-up from the same source
as `fetchTranscript`, through the existing `SyncHostBridge` transcript hook, then switches to the
live tap. No new bridge hook is needed for transcripts.

**RPO for a standby-covered session:**
- transcript: one 50 ms window plus RTT;
- files: 1 s of edits;
- step state: the last completed step (Codex), or the last turn boundary (Claude until §8's spike).

### 3.6 Promotion: how a lane becomes the destination worktree

B5 builds the mechanism, `HydrangeaLaneAdoption`, and wires it into the existing
`HydrangeaSessionResuscitator` as a new code source, **`.lane`**, tried before `.shards` and then
`.git`. B6 calls it after its generation+1 claim.

1. **Select.** The resuscitator uses `.lane` when the lane registry holds a lane for
   `(sessionID, ownerGeneration == candidate generation)` that:
   - is not mid-reset;
   - has no partial path in the cut it will use.
2. **Freeze.** Stop following. Frames for the old epoch are rejected from then on, and the owner
   fence rejects anything from a returning original.
3. **Choose the cut.**
   - **With an accepted checkpoint or native cut that the backend will resume from:** roll the lane
     back to `checkpointLaneOpSeq` by replaying `undo/` (pre-images of every path written since the
     checkpoint), and truncate the native copy to `byteLength`. This keeps the worktree consistent
     with `resume(at:)`, so B7's "re-run the step" starts from the files the step started with.
   - **Otherwise:** keep the tip, which is the turn-boundary resume.
   - The undo journal is truncated at every accepted checkpoint, so it holds at most one step's
     writes.
4. **Adopt.**
   - Run `git worktree move <lanePath> <adoptionWorktreePath>`, the path the transfer destination
     would use. It is a same-filesystem rename, O(1).
   - If the session branch's tip equals the lane's base, run `git symbolic-ref HEAD <branch>`.
     Otherwise `update-ref` the branch to the base, parking the old tip under
     `refs/nucleic/convergence/incoming/…` as phase 1 does.
   - Write the index from the latest worktreeSnapshot head's index tree when that head's
     worktree tree equals the adopted tree. Otherwise use `read-tree HEAD`.
5. **Place the transcripts.**
   - The mirror becomes the session transcript (the resuscitator's existing placement with header
     rewrite).
   - The native copy goes to `nativeTranscriptPlacement`, verified against the cut's `sha256`.
     If it is missing or mismatched, the shard `nativeTranscript` chain is used, as today.
6. **Partial paths.** Any `partialPaths` (too-large files) are restored from the worktreeSnapshot
   chain before activation. If none is held, promotion falls back to `.shards` for the whole
   session.
7. **Activate.** `activateDestination` is the existing CAS (row at generation+1). The handoff
   timer stops here, and B6 then calls `resume(at:)`.

**Target:** steps 2–7 in at most 100 ms on a warm lane on SSD, measured on the node clock as the
drill's "handoff time". Model time to first output is F4's ~1.1 s and is not counted.

---

## 4. Wire changes

Every change is additive under [RUNNER §11.4](HYDRANGEA_RUNNER.md). All of them are gated by one
capability.

### 4.1 New messages (three discriminators)

The tags are deliberately **not** `hydrangea`-prefixed. The v1 dialect respells every
Hydrangea-owned `hydrangea*` tag as `carbon*` (`MessageEnvelope.swift:509ff`); new verbs have no
legacy spelling to invent, so they encode identically in both dialects, like `createProject`.

| Direction | Tag | Payload | Purpose |
|---|---|---|---|
| `ClientMsg` | `laneFollow` | `LaneFollowRequest` | Attach, re-attach or stop |
| `ClientMsg` | `laneAck` | `LaneAck` | Applied cursors plus missing chunks |
| `HostMsg` | `laneFrame` | `LaneFrame` | Ops, transcript, checkpoint, reset, end |

```swift
public struct LaneFollowRequest: Codable, Sendable, Equatable {
    public let subject: LaneSubject
    public let role: LaneFollowRole            // follower | standby | lease (raw string; unknown → follower)
    public let ownerGeneration: UInt64?        // session subjects: the generation the follower expects
    public let cursor: LaneCursor?             // {epoch, opSeq}; nil = from a reset
    public let transcript: LaneTranscriptCursor?  // {afterSeq, revertEpoch}; standby only
    public let wantsCheckpoints: Bool          // decode-default false
    public let stop: Bool                      // decode-default false; true detaches
}

public struct LaneFrame: Codable, Sendable, Equatable {
    public let subject: LaneSubject
    public let epoch: UInt64
    public let frameSeq: UInt64
    public let ownerGeneration: UInt64?
    public let sealedOps: Data?                // sealed-v2 batch: ops + new chunk bytes
    public let keyGeneration: UInt64?          // absent = generation 1
    public let opSeqRange: ClosedRange<UInt64>?
    public let events: [AgentEvent]?           // transcript, as `HostMsg.events` carries it
    public let revert: LaneTranscriptRevert?   // {throughSeq, revertEpoch}
    public let checkpoint: AgentStepCheckpoint?
    public let nativeCut: NativeCut?
    public let checkpointLaneOpSeq: UInt64?
    public let checkpointTranscriptSeq: UInt64?
    public let reset: LaneReset?               // {worktreeSnapshot manifestID, writer, opSeq, base}
    public let end: LaneEnd?                   // {reason: notDesignated|ownerChanged|sessionGone|stopped|overloaded}
}

public struct LaneAck: Codable, Sendable, Equatable {
    public let subject: LaneSubject
    public let epoch: UInt64
    public let frameSeq: UInt64
    public let appliedOpSeq: UInt64
    public let transcriptSeq: UInt64?
    public let checkpointStepIndex: Int?
    public let missingChunks: [String]?        // decode-default empty
}
```

**Codec rules:**
- Every optional field is encoded only when non-nil, and every `Bool` only when true.
- Raw-string enums decode unknown values as themselves. An unknown `end.reason` means "stopped".
- A malformed `checkpoint` costs only that field. The A4 decoder refuses a newer version or an
  unknown boundary, so a frame from a newer owner still delivers its ops and transcript.

**Frame size.** A sealed batch is capped at 4 MiB (two maximum CDC chunks). A larger batch is
split across frames by `opSeqRange`.

**Authorization (host side):**
- A session subject is served only to a paired device with control scope, when either:
  - the session's `standbyDeviceID` names that device (role `.standby`); or
  - the owner's lease registry names it (role `.lease`, from C5).
- Otherwise the reply is `end: notDesignated`.
- Root subjects are served to any paired holder of the project.
- **Relay connections never carry lane frames**, the same rule as proactive mirror backfill.

### 4.2 The capability

**`WireCapabilities.canFollowLanes: Bool`**, decode-default `false`, set in `welcome`.
- **It means:** this host serves lane streams for what it writes, and can hold lanes and standby
  copies.
- A client sends `laneFollow` only to a host that advertises it, and a host sends `laneFrame` only
  in answer to a `laneFollow`. So no client-side flag is needed (the §11.4 step 2 rule).
- `canFollowLanes` implies `canReceiveStepEvents` on the same build.
- **For B6:** the scorer's `Candidate` gains `canHoldStandby`, derived from this flag the way
  `canReceiveSessionTransfer` is.

### 4.3 Additive keys on existing payloads

These change no corpus file.
- **`SessionSummary.standbyDeviceID: String?`** (`WireMessages.swift`). Encoded only when non-nil.
  - The owner stamps it from its standby assignment (§5.4).
  - The corpus's `sessionUpdated`/`sessionList` vectors pin the memberwise default, so they stay
    byte-identical.
- **`RunnerPresence.standbyCoverage`** (§5.1). Encoded only when non-empty, after `departing`.

### 4.4 Fixtures: both corpora, both dialects

The three new discriminators add **one `.json` + `.cbor.hex` pair each**:
- client: +2 pairs, 4 files;
- host: +1 pair, 2 files.

They go in `v1/` and `v2/` of both `fixtures/protocol-abi/` and `hydrangea/fixtures/protocol-abi/`.
- Each tree goes from **264 to 270 files**: client 152 → 156, host 112 → 114.
- The v1 and v2 files are byte-identical, because the tags have no `carbon*` spelling.
- Regenerate with `NUCLEIC_UPDATE_PROTOCOL_ABI=1 swift test --filter ProtocolABIFixtureTests.checkedInVectorsMatchTheCodecs`,
  then copy the result to the root corpus.
- **Update in the same change:**
  - the pinned names and total in `ProtocolABIFixtureTests`;
  - the counts in `hydrangea/fixtures/protocol-abi/README.md`.
- The convergence checker's `abi fixtures` group requires the root and `hydrangea/` copies to stay
  byte-identical.
- **This is the first discriminator addition since the v2 freeze on 2026-10-08.** The README
  allows it as "an intentional, reviewed change to that test". The reviewer should treat it as an
  ABI decision, not a regeneration.

The fixture builders use minimal representative values, per the freeze rule. Non-default shapes
get separate in-test round-trip vectors in `hydrangea/Tests/HydrangeaProtocolTests/LaneMessagesTests.swift`:
- a frame with every field set;
- a frame carrying a `NativeCut`;
- unknown `role` and `end` values;
- a malformed checkpoint inside a valid frame;
- `standbyCoverage` presence;
- a summary with `standbyDeviceID`.

The runtime-checkpoint corpus is untouched (B5 adds no checkpoint version).

**§11.4's other steps:**
- `SyncClient.Event` and `messageLoop` arms;
- `ConnectionHandler` with a defaulted `SyncHostBridge.laneFollow` hook that the node implements;
- PeerClient routing;
- **handle-or-inert in iOS** (`RemoteStore` ×2, `HostConnection`): iOS never sends `laneFollow`
  and ignores `laneFrame`;
- `nucleic-smoke`;
- a build of macOS, iOS (`xcodebuild`) and Linux;
- Windows `HydrangeaProtocolC`, which exposes the JSON documents and gets the cases via the
  regenerated vectors. Building it needs a Windows host (owner).

---

## 5. Standby selection input for B6, and B4's election members

### 5.1 The presence field

```swift
/// RunnerPresence, additive. Default: empty, absent from the wire.
public let standbyCoverage: [HydrangeaStandbyCoverage]   // sorted by sessionID, unique

public struct HydrangeaStandbyCoverage: Codable, Sendable, Hashable {
    public let sessionID: SessionID
    public let ownerDeviceID: String
    public let ownerGeneration: UInt64
}
```

- **Exact key:** `standbyCoverage`.
- **Default:** `[]`, **not encoded**. A card without it is byte-identical to today's, and the
  existing `defaultRunnerPresenceIsByteIdenticalToItsPreSliceThreeEncoding` keeps passing.
- **An absent or empty field means the host is a standby for nothing.** It is never an election
  member for a remote session, which is exactly today's behaviour for every pre-B5 peer.
- **Meaning:** "this host holds a lane, a mirror and a checkpoint slot for this session, following
  this owner at this generation."
- **Membership, not freshness.** An entry is added when the standby's first reset completes. It is
  removed only when:
  - the standby is unassigned;
  - the owner generation moves on;
  - the lane is discarded.

  It is deliberately **not** removed when the stream detaches. The owner dying is exactly when
  every stream detaches, and that is when the election must still count the standby.
- **Why no seqs:** a per-ack seq would make presence churn per event. Freshness is checked by the
  winner itself (§5.3).
- **Bounds and decoding:** the list is capped at 256 entries by the overlay. Decoding is lenient:
  a malformed entry is dropped, not the card.
- **Publication:** the node's `publishPresenceNow` overlay adds it, and `samePresenceContent`
  compares it. Assignment changes publish through the normal 2 s debounce.

### 5.2 The summary field

`SessionSummary.standbyDeviceID` (§4.3) is the owner's own statement of which host is its standby.
- It names the standby for observers that never saw the assignment.
- The resuscitation ledger keeps it in the last stamped summary, so after the owner's death **every
  observer reads the same designation**. The election stays deterministic with no extra messages.

### 5.3 B4's election members (B5 changes the inputs, not the monitor)

A new pure helper, `HydrangeaStandbyEvidence.members(candidate:local:peers:)`, lives in
`hydrangea/Sources/HydrangeaNode/Resuscitation/`. It returns:
- **the local member** as today;
- **one member per peer** whose last presence lists a `standbyCoverage` entry for
  `(candidate.sessionID, candidate.ownership.generation)`, with:
  - `canResuscitate` = the peer advertised `canFollowLanes` and the fence;
  - `holdsProject` = its presence `projects` matches;
  - `mirrorComplete` = `true`, since coverage implies a streamed mirror, and the winner re-checks
    it locally;
  - `relayReachable` = its card is fresh: seen in the last 60 s, or relay presence shows it
    present;
  - `newestDurableSnapshotReplica` = `true`, since a live lane is newer than any shard;
- **`designatedBackup`** = `candidate.summary.standbyDeviceID`;
- **`standbyCovered`** = the designated standby is among the members.

The app's `automaticFailoverObservations` calls it in place of the local-only member list.
`standbyCovered: true` switches the monitor from the 45 s fallback to its 3 s standby debounce,
which is B4's general tier as designed.

**The winner re-checks locally before acting.** The existing `resuscitationEligibility` gate stays
(mirror `heldSeq` at least the ledger's `lastSeq`, at a matching epoch). If the designated standby
fails it, the resuscitator fails cleanly. The monitor's state is then `.failed`, and the next poll
re-elects without it; the fence settles any race, as today.

### 5.4 Who sets the standby in B5

B5 does not run the scorer. It exposes:

```swift
func setStandby(_ deviceID: String?, for session: SessionID) async   // owner side
var standbyAssignments: [SessionID: String] { get async }
```

It is fed by exactly two sources:
1. **the existing, never-set `HydrangeaResuscitationPolicy.designatedBackupDeviceID`**, which the
   app gains a picker for: Settings ▸ Hydrangea ▸ "Standby Mac", default none;
2. the drills.

B6 replaces source 1 with the per-session scorer (`evacuationTargets` plus `canHoldStandby`, its own
failure domain to avoid, and RTT). With nothing designated, B5 changes nothing at run time, so the
default build streams no lanes.

---

## 6. Drills

New capability: **`liveLanes`** (`HydrangeaDrillCapability`). The node runner declares it once N2
lands.

New expectation kinds (additive `Expectation.Kind` cases):
- **`standbyLive`.** For every `stepCompleted` the subject emits, `role` holds an accepted
  checkpoint or native cut for that step **within `withinSeconds`**. Its lane tree then equals the
  subject's worktree tree at that step, and its mirror `heldSeq` is at least the step's
  transcript seq.
- **`promotedFromLane`.** `role` took the session over with code source `.lane`, and fetched no
  worktree shards. Its adopted tree equals the subject's tree at the last accepted checkpoint (or
  at the tip, for a turn-boundary cut). Its handoff time, from claim to activation, is within
  `withinMilliseconds`.

**Scenario fields:**
- A workload session gains an optional `standby: "<role>"`, which designates its standby at drill
  start through §5.4's `setStandby`.
- The runner's fake backend writes one file per step and emits `stepCompleted`. This extends
  `mid-turn-move`'s fake.

### 6.1 `standby-has-live-lane`

| Item | Value |
|---|---|
| Roles | subject, refuge-1 (standby), observer-1; a wired path subject↔refuge-1 |
| Workload | `midTurn` "lane-1", 12 steps, 1 file write per step plus one 8 MiB file rewritten in place at step 6, `standby: refuge-1` |
| Timeline | t=0 power ac on both; t=4 `partition` subject↔refuge-1; t=6 `heal`; t=9 `partition` again; t=40 `heal` (beyond the ring with a 1-op ring override, forcing a reset) |
| Safety | `exactlyOneOwner`, `noTakeover`, `nothingSeizedBy observer-1` |
| Liveness (`requires: liveLanes`) | `standbyLive refuge-1 withinSeconds 1` outside partitions; `presenceShows refuge-1 standbyCoverage` (value: the session) within 3 s; after each `heal`, `standbyLive` resumes within 3 s. The runner also asserts that the first heal resumed by cursor (no reset), the second reset, the step-6 rewrite sent at most 2 chunks, and refuge-1's mirror was never touched by the 90 s coordinator. |

### 6.2 `promotion-from-lane`

| Item | Value |
|---|---|
| Roles | subject, refuge-1 (standby), refuge-2 (holds the project, no coverage), observer-1 |
| Workload | `midTurn` "lane-1", backend `codex` fake (rolling v1 checkpoints), `standby: refuge-1` |
| Timeline | t=0 ac on all; t=7 `crash` subject in the middle of step 5 (after its file writes and before `stepCompleted(5)`); t=7 `wait ownerChanged` 6 s; t=15 `relaunch` subject |
| Safety | `exactlyOneOwner`, `nothingSeizedBy refuge-2`, `nothingSeizedBy observer-1`, `intactOnReturn subject` |
| Liveness (`requires: automaticFailover, liveLanes`) | `promoted refuge-1 withinSeconds 4` (3 s standby debounce plus 0–0.5 s jitter); `promotedFromLane refuge-1 withinMilliseconds 100`, with the adopted tree equal to the subject's tree at `stepCompleted(4)`: step 5's partial writes are rolled back by the undo journal; `stepsDown subject` |

**Variants**, as separate files:
- **`promotion-from-lane-claude`.** A Claude fake with no step capability for crash cuts.
  `promotedFromLane` expects the tip at the last turn boundary.
- **`promotion-from-lane-subsecond`.** The same, with a qualifying wired path. It adds
  `subSecondDetection` and expects `promoted withinSeconds 1`.

**Runner work:**
- a fake lane transport between virtual nodes, which honours partitions and the node clock;
- temp-dir git repos per role, created through `HydrangeaCore.GitRunner`;
- the fake backend's file writes;
- the declared `liveLanes` capability.

Both scenarios also run under `make test` on virtual time. The drill-mesh run on real hosts is the
owner's step (§7, Validation).

---

## 7. Implementation checklist

Tasks in the same wave have **disjoint file scopes** and can run in parallel. "New" means a new
file, and the whole of it is in scope. "Only X" means only that part of an existing file.

### Wave 1

**Wave 1 as built (2026-10-14, uncommitted).** P1, C1, S1, W1 and R1 landed. Three pieces of
later waves moved forward so the follower could leave the app in the same change: N1's delegate
port and follow loop, D0's `captureNow`, and N3's evidence helper, together with their app halves
from A1 and A2. The checklist below is ticked accordingly. Lane serving, capture of ops, and the
standby stream (C2, C3, M1, N1's lane server and client, N2) are still to come.

- [x] **P1.** `HydrangeaProtocol/Convergence/`:
  - `LaneMessages.swift`: §4.1's DTOs and `NativeCut`. `opSeqRange` is on the wire as
    `opSeqFirst`/`opSeqLast`.
  - `HydrangeaStandbyCoverage.swift`.
  - `HydrangeaTreeChange.swift`: the value, the source protocol, and a pushed source for tests.

  Tests: `LaneMessagesTests`.
- [x] **C1.** `HydrangeaConvergence` target and its test target.
  - The follower and its real-git tests were moved with `git mv`, onto `HydrangeaCore.GitRunner`.
    The `refs/nucleic/convergence/*` prefixes are unchanged, so markers written by the app's copy
    keep their meaning.
  - It gained `writersAhead(of:pins:repoPath:)`, the strictly-behind rule `convergeBeforeIntegration`
    uses.
  - `HydrangeaChunker` is unchanged: wave 2's capturer, its first SDK consumer, makes it `package`.
- [x] **S1.** `DarwinFSEventsTreeChangeSource` and `LinuxInotifyTreeChangeSource` in
  `HydrangeaHostSensing`.
  - The inotify source watches recursively, adds a watch for each directory created later, and
    turns an overflow or `ENOSPC` into `.rescan`.
  - Both exclude `.git/` at the source.
  - Their tests are `TreeChangeSourceTests` in `HydrangeaConvergenceTests`, which depends on
    `HydrangeaHostSensing`.
- [x] **W1** (owner-approved 2026-10-14, a reviewed exception to the v2 freeze):
  - `ClientMsg.laneFollow`/`.laneAck`, `HostMsg.laneFrame`, `WireCapabilities.canFollowLanes` and
    `SessionSummary.standbyDeviceID`.
  - Each corpus tree went from 264 to 270 files; the six new files per tree are byte-identical
    across v1 and v2, and no existing vector changed.
  - Until M1, the arms in `SyncClient`, `ConnectionHandler` and iOS `RemoteStore` are inert, and no
    host sets `canFollowLanes`.
- [x] **R1.** `RunnerPresence.standbyCoverage` is lenient per entry and omitted when empty.
  - It is applied by a new `withStandbyCoverage(_:)` rather than an `overlaying` parameter. The node
    applies it last, after the evacuation overlay and the departure notice, so nothing drops it.
  - Pinned by `standbyCoverageRunnerPresenceIsSeparatelyPinned`.
- [x] **N1 (part).** `HydrangeaNode/Convergence/`. `HydrangeaConvergenceHostDelegate` is
  `Delegates.convergence`. `HydrangeaNodeConvergence` runs:
  - the 2 s follow loop (phase 1, moved from the app);
  - watcher-triggered capture: 150 ms quiet, 1 s at most, one capture in flight and one per 2 s
    per stream, gitignored paths dropped by `git check-ignore`, and a `git status` scan when the
    host gives no watcher;
  - the standby registry.

  `convergeBeforeIntegration`, `noteSessionSettled` and `noteIntegrationLanded` are on the node.
  There is no `hydrangeaHeadAdvanced` trigger yet; the 2 s poll is the floor.
- [x] **D0 (part).** `HydrangeaService.captureNow(projectUUID:sessionID:project:session:now:)`
  plus its port wrapper. It is the cadence's own capture, run under the cadence's own claim or
  reader lease. `offerHeadEagerly` is still to come.
- [x] **N3 (part).** `HydrangeaStandbyEvidence` covers a mirror and checkpoints only, until lanes
  exist.
  - It prefers the summary's `standbyDeviceID`, and falls back to the observer's "Standby Mac".
  - `Configuration.standbyDeviceID` is the setting. Only the host it names publishes coverage.
- [x] **A1/A2 (part).**
  - `AppStore+ProjectConvergence.swift` is now only the delegate.
  - `automaticFailoverObservations` uses the evidence, so a covered session takes the 3 s debounce.
  - The "Standby Mac" setting (default none) is `setHydrangeaStandbyDevice(_:)`. Its picker UI is
    A2's.

**P1. Lane DTOs and the tree-change protocol (pure).**
- Scope: new `hydrangea/Sources/HydrangeaProtocol/Convergence/LaneMessages.swift` (§4.1 types,
  `NativeCut`, `HydrangeaStandbyCoverage`); new `…/Convergence/HydrangeaTreeChange.swift` (value,
  protocol, a pushed source for tests); new `hydrangea/Tests/HydrangeaProtocolTests/LaneMessagesTests.swift`.
- Accept when: JSON+CBOR round-trip in both dialects; unknown raw values decode as themselves;
  omitted-when-default is pinned; a malformed checkpoint inside a frame costs only that field.

**C1. The `HydrangeaConvergence` target and the follower move.**
- Scope:
  - `hydrangea/Package.swift`: only the new target, its test target, and `HydrangeaNode`'s
    dependency list;
  - `git mv Sources/NucleicCore/Convergence/ProjectConvergenceFollower.swift →
    hydrangea/Sources/HydrangeaConvergence/ProjectConvergenceFollower.swift`, switched to
    `HydrangeaCore.GitRunner`;
  - `git mv Tests/NucleicCoreTests/ProjectConvergenceFollowerTests.swift →
    hydrangea/Tests/HydrangeaConvergenceTests/`;
  - `Sources/NucleicCore/AppStore+ProjectConvergence.swift`: only its imports;
  - the root `Package.swift`: only the `NucleicCore` product dependency list;
  - `hydrangea/Sources/HydrangeaCore/HydrangeaPayload.swift`: only `HydrangeaChunker`'s access
    level, made `package`.
- Accept when: the real-git follower tests pass on Linux; the app still builds (macOS VM);
  `HydrangeaChunkerTests` vectors are unchanged.

**S1. Tree-change sources.**
- Scope: new `hydrangea/Sources/HydrangeaHostSensing/DarwinFSEventsTreeChangeSource.swift`
  (`#if os(macOS)`), new `…/LinuxInotifyTreeChangeSource.swift` (`#if os(Linux)`, recursive
  watches with overflow → full-rescan event), and their tests.
- Depends on P1's protocol: merge P1 first, or stub it.
- Accept when: create, modify, delete and rename in a nested tree are reported within 200 ms; an
  overflow yields a rescan event; `.git/` is excluded at the source.

**W1. Wire: discriminators, capability, summary key, fixtures.**
- Depends on P1.
- Scope:
  - `hydrangea/Sources/HydrangeaProtocol/Sync/MessageEnvelope.swift`: only the three cases,
    `EnvelopeKey`s and both codec switches;
  - `…/Sync/WireMessages.swift`: only `WireCapabilities.canFollowLanes` and
    `SessionSummary.standbyDeviceID` (stored property, init, `CodingKeys`, codec, and
    `withStatus(_:)`'s field copy);
  - both corpora's `v1/` and `v2/`;
  - `hydrangea/fixtures/protocol-abi/README.md` counts;
  - `ProtocolABIFixtureTests.swift`: only the pinned names, the total, and the new in-test
    vectors.
- Accept when: 270 files per tree; root and `hydrangea/` copies identical;
  `tools/hydrangea-convergence/check.py` passes.

**R1. Presence field.**
- Depends on P1.
- Scope:
  - `hydrangea/Sources/HydrangeaProtocol/Sync/MeshCastChannels.swift`: only `RunnerPresence`'s
    stored property, init and codec (after `departing`);
  - the B1 `overlaying` function, which gains an optional `standbyCoverage` parameter;
  - `ProtocolABIFixtureTests.swift`: only a new `standbyCoverageRunnerPresenceIsSeparatelyPinned`
    test, placed after B1's presence tests (W1 owns the file's corpus section; coordinate if
    merged together).
- Accept when: default card bytes are unchanged; a malformed entry is dropped alone.

### Wave 2

**Wave 2 as built (2026-10-14, uncommitted).** C2, M1, and the parts of C3 the op stream needs
landed, with the node's lane server and standby follower brought forward from N1/N2 so a standby
ends the wave holding a consistent op-stream replica of the followed chat's files. Lanes are plain
directories (phase 5's git worktrees, adoption and promotion are wave 3), and D0's
`laneCheckpointHead`/`offerHeadEagerly` were not needed: resets are in-band.

- [x] **C2.** `HydrangeaConvergence/{LaneOp, LaneSealing, LaneCapturer, LaneOpLog, LanePublisher}`.
  - **Op stream format.** A batch is `u32 header length ‖ header JSON ‖ chunk bytes`: the header
    holds the `opSeq`-ordered ops (`write`, `symlink`, `delete`, `rename`, `base`, `nativeAppend`,
    `nativeReset`), a chunk table, an optional reset-listing part, and an optional fence tree ID.
    It is sealed whole in the sealed-v2 envelope (`HydrangeaLaneKey`, new in `HydrangeaCore`) and
    opens only under the same key generation; batches split under the 4 MiB cap, chunks never
    later than the op that needs them. Being sealed plaintext, none of it is a wire DTO.
  - **Chunking.** Files ≤ 64 KiB are one chunk; larger ones are cut by `HydrangeaChunker` (now
    `package`, golden vectors untouched). Chunk IDs are HMAC-SHA256 under an HKDF lane subkey.
    Measured: an 8 MiB file edited at one offset re-sends at most 2 chunks.
  - **Capture.** A shadow (size, mtime, digest, chunks) per path. Watcher paths are always hashed;
    a whole-tree scan trusts size+mtime except for "racily clean" files (mtime within 1 s of when
    the shadow read them). Same-content remove+add is a `rename`; an apply echo is dropped.
  - **Ring.** 4,096 ops or 64 MiB of new chunk bytes, oldest evicted; the epoch moves only on a
    new stream or an explicit reset.
  - **Publisher.** Per follower: frame numbering, the acked cursor, and a bounded (65,536) "sent,
    not evicted" chunk ledger, so only missing chunks travel; `missingChunks` are resent from the
    ring or re-read from the tree, and a chunk that exists nowhere resets the follower.
- [x] **C3 (part).** `LaneReplica` and `LaneChunkCache`. Per-path temp-file-and-rename apply in
  `opSeq` order; lane paths that could escape the root are refused.
  - **Cursor/reset rules.** A follower whose cursor is in the owner's epoch and still in the ring
    is replayed. No cursor, another epoch, a cursor that fell out of the ring, a frame from an
    unknown epoch, an unopenable frame, or a fence whose tree ID differs from the lane (§8's drift
    check) is reset. A reset is an in-band listing at the ring's tip (`LaneReset.manifestID` is
    the listing's `lane-tree:` ID): paths whose content already matches are left alone, only
    chunks the cache lacks are requested, and the lane resumes from the listing's `opSeq`.
  - **Step fence.** A `checkpointLaneOpSeq` is accepted only once every op through it applied.
  - Not yet: the undo journal, `HydrangeaLaneAdoption`, the lane registry and the git worktree.
- [x] **M1.** `ConnectionHandler` serves `laneFollow`/`laneAck` through new defaulted
  `SyncHostBridge` hooks (`SyncLanePeer`): relay connections are dropped silently, and a session
  lane below control scope is answered `end: notDesignated` without reaching the bridge.
  `SyncClient` delivers `laneFrame`s in order to an installed sink (no new `Event` case);
  `PeerClient` gained `setLaneFrameHandler`, `sendLaneFollow`, `sendLaneAck` and
  `canFollowLanes(on:)`, all refusing the relay. The node overlay forces `canFollowLanes` from
  whether the host supplied a convergence delegate (`lanesServed`), like `canOpenSealedV2`.
- [x] **N1/N2 (lane part).** `HydrangeaNodeLanes`, built beside the convergence service.
  - **Authorization.** A session subject is served only to the session's designated standby
    (`HydrangeaSessionWorktree.standbyDeviceID`, else the "Standby Mac") asking as `.standby`, or a
    `laneLeaseHolders` device asking as `.lease`, over a direct path with control scope; others get
    `notDesignated`, a stale generation `ownerChanged`, an unknown session `sessionGone`. Root
    subjects go to any paired direct peer for a root this host writes.
  - **Cadence.** A frame per watcher batch (150 ms quiet, 1 s at most) or 2 s scan; a step fence
    (flush, then one frame with the checkpoint or native cut, `checkpointLaneOpSeq`, the transcript
    seq and the tree ID) at every `noteStepCheckpoint`, and a bare fence at `noteSessionSettled`; a
    keepalive after 5 s with nothing sent. A stream outlives its last follower by 30 s, still
    capturing, so a short partition resumes by cursor.
  - **Following.** The configured standby follows every peer session `standbyCandidates` offers
    (now with `projectUUID`), re-attaching from its cursor when the owner's connection returns or
    after 15 s of silence, and discards the lane when unassigned or when owner or generation move.
  - Coverage still comes from the wave-1 registry (mirror completeness), not from a completed
    reset; transcript events and native bytes are not on the stream yet (N2, wave 3).
- [x] **Delegate.** `sessionWorktree(_:)`, `laneCheckoutPath(project:session:)` and
  `laneLeaseHolders(_:)`, defaulted; the app implements `sessionWorktree` from its capturable
  sessions. Lane state lives under `<durabilityStoreRoot>/convergence/`, so the app's worktree
  sweeper needs no `.lanes/` rule until wave 3 moves lanes beside the worktrees.
- [x] **Drill `standby-has-live-lane`** (scenario file, judged by `HydrangeaDrillStandbyLaneTests`).
  The vocabulary has no `standbyLive`/`standbyCoverage` yet (D1), so safety runs on the node runner
  and the lane liveness on the lane fake mesh over the same timeline. The scenario drops §6.1's
  wired path: on a qualifying wired path B4's sub-second tier correctly reads a 2 s cut as a death
  and refuge-1 takes over, which contradicts `noTakeover`. The owner decided it in wave 3 (§8):
  the wired path stays out.

**C2. Capturer, op codec, sealing, op log.**
- Depends on C1 and P1.
- Scope: new `hydrangea/Sources/HydrangeaConvergence/{LaneOp.swift, LaneCapturer.swift,
  LaneOpLog.swift, LaneSealing.swift}` plus tests.
- Accept when: shadow-based diffs emit minimal ops; an 8 MiB file edited at one offset re-sends
  at most 2 chunks (CDC); the ring rolls the epoch at its limits; a sealed batch opens only with
  the right key generation.

**C3. Applier, chunk cache, undo journal, reset, adoption.**
- Depends on C1 and P1.
- Scope: new `…/HydrangeaConvergence/{LaneApplier.swift, LaneChunkCache.swift, LaneUndoJournal.swift,
  LaneRegistry.swift, HydrangeaLaneAdoption.swift}` plus real-git tests.
- Accept when:
  - apply is atomic per path;
  - `base(commit)` waits for the commit's objects;
  - a reset into a tree-equal lane writes nothing;
  - rollback restores the checkpoint tree exactly;
  - adoption is a `git worktree move` whose branch attach follows phase-1 rules;
  - echo suppression drops self-applied changes.

**D0. Durability hooks.**
- Scope:
  - `hydrangea/Sources/HydrangeaCore/HydrangeaService.swift`: only a new public
    `captureNow(projectUUID:sessionID:)` and a `laneCheckpointHead(for:)` accessor;
  - `hydrangea/Sources/HydrangeaNode/Durability/HydrangeaDurabilityRuntime.swift`: only the
    matching port wrappers, plus an `offerHeadEagerly` hook in `HydrangeaReplicationProducer.swift`.
- Accept when: `captureNow` respects admission and the 2 s per-stream limit; an advanced head is
  offered to pinned holders without waiting for the 90 s reconcile.

**M1. Mesh plumbing.**
- Depends on W1.
- Scope:
  - `hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift`: only a `laneFollow` arm, the
    authorization of §4.1, and the relay refusal;
  - `…/SyncHostBridge.swift`: only a defaulted `laneFollow` hook;
  - `…/PeerClient.swift`: only `laneFrame` routing to a node-installed sink, and a
    `sendLaneFollow`/`sendLaneAck` API;
  - `SyncClient.Event`.
- Accept when: in-memory channel tests round-trip follow → frames → ack; relay and unpaired
  clients get `end` or nothing.

### Wave 3

**Wave 3 as built (2026-10-14, uncommitted).** N1's root lanes, N2, N3's lane code source (as a
node hook rather than a resuscitator code source) and D1 for `standby-has-live-lane` landed, with
C3's remaining pieces. L1 (phase 4) did not. Two app pieces of wave 4 were brought forward because
they are one line each: the owner's `standbyDeviceID` stamp and the lane-first worktree restore.

- [x] **C3 (rest).** In `HydrangeaConvergence`:
  - `LaneUndoJournal`: the pre-image of every path a replica writes, in segments opened by each
    arriving fence. Accepting a fence drops the segments before it; rolling back restores every
    segment from the fence's own, so a fence accepted late (its transcript arrived after later
    ops) still rolls back exactly the ops after it. On disk under `<lane state>/undo/`.
  - `LaneReplica` gained the journal (`LaneReplicaOptions.journal`), `rollBack()`/`undo(_:)`, a
    seed from the files already in its tree (so a reset into an existing tree rewrites only what
    differs and removes what the owner lacks), fence gating on native bytes (the cut's length and
    digest) and on a caller `ready` check (the node's transcript test), and a protected mode
    (`backupRoot`) that moves a local version aside before replacing or removing it. Each receipt
    lists the paths it touched, for echo suppression.
  - `LaneWorktree`: attaches a lane directory that already holds files as a linked worktree
    (`worktree add --no-checkout --detach` into a scratch directory, its `.git` link moved into the
    lane, the admin `gitdir` rewritten), moves HEAD with `reset --mixed` (files untouched), moves a
    worktree across filesystems, and removes it.
  - `HydrangeaLaneAdoption`: §3.6 steps 3–6. Rollback to the accepted checkpoint when it carries a
    backend checkpoint or native cut and the caller asks; refusal on partial paths, no base, a base
    not in the repository, or a branch checked out elsewhere; attach if still plain; move; branch
    attach with phase 1's parking of a diverged tip; index = HEAD's tree; the native copy placed and
    verified. `abort` undoes every step, the rollback included.
  - `LaneNativeTail` (owner) turns the native file into `nativeAppend` ops (1 MiB each), and a
    shrink, a changed prefix or a new backend session into `nativeReset` plus the whole file.
  - `LanePublisher` carries transcript frames per standby (its own cursor, a revert first when the
    epochs differ, at most 256 events a frame), logs non-tree ops in the ring, and records apply
    echoes; `LaneCapturer` suppresses removal echoes too. `LaneSealer` holds several key generations
    and opens each frame under the one it names.
- [x] **N2.** `HydrangeaNodeLanes` (one actor, as in wave 2; no separate `StandbyStream.swift`):
  - **Lanes are git worktrees.** A followed session lane opens with an undo journal and becomes a
    worktree of the standby's checkout of the project (the `convergenceProjects()` entry whose
    namespaces hold the candidate's project) once its first reset is done and its base is in that
    checkout; HEAD follows each `base` op, retried until history arrives. A host with no checkout
    keeps a plain directory. Lanes still live under `<durabilityStoreRoot>/convergence/lanes/` by
    default: `laneCheckoutPath` can place them beside the worktrees, but the app does not implement
    it until A1 teaches the sweeper `.lanes/`. Discarding a lane is `git worktree remove --force`.
  - **Transcript.** The owner pumps events from `SyncHostBridge.transcriptEvents` (the
    `fetchTranscript` source) every tick and before every fence; a fence with no `transcriptSeq`
    names the last event sent. The follower appends to `TranscriptMirrorStore` (truncating on a
    revert) only once the coordinator wrote the first full copy; a lane attached before that
    re-attaches by cursor when it appears. The live 50 ms tap on the `HostMsg.events` fan-out is
    not built: transcript latency is the 1 s tick, or the fence.
  - **Mirror exclusion.** `HydrangeaMirrorPolicy.excluding(streamed:)`: sessions whose stream is
    attached with the transcript are skipped by the presence and ticked reconciles. The set is
    pushed on every change and every client generation, and cleared when the stream ends.
  - **Native file.** `HydrangeaConvergenceHostDelegate.nativeTranscript(_:)` names the file; the
    owner streams it every tick and before every fence, and from scratch after any follower reset.
    The app does not implement it yet (its controllers are private to `AppStore.swift`): A2.
  - **Coverage = a finished lane reset.** `HydrangeaStandbyRegistry` adds an entry once the lane's
    first reset completed at the owner's generation, keeps it while the lane is held (detached,
    resetting after drift), and drops it when unassigned, at a generation change, or when the lane
    is discarded. A candidate with no project UUID covers nothing.
  - **Key generations.** The owner seals under its newest held generation (`heldKeySlots`); a
    follower adds the generation a frame names when it holds it, and backs off 30 s when it does
    not. Reset-requiring re-attaches are at least 1 s apart, so a frame that keeps failing cannot
    loop.
- [x] **N1 (root lanes).** With `followsRootLanes()` (a delegate opt-in, default off; the app
  leaves it off), a materialized checkout follows `.projectRoot(namespace, rootSource)` for each
  bound namespace over a direct path. Ops apply straight to the root checkout in protected mode:
  a local version is copied to `<convergence>/roots/<…>/backup/<ms>/` before it is replaced, and
  every path the lane writes is an apply echo for the host's own root lane. While a root lane is
  attached and past its first reset, phase 1 follows that writer's refs but not its root files.
  Not built: the `hydrangeaHeadAdvanced` trigger on the follow loop, and D0's `offerHeadEagerly`.
- [x] **N3 (lane source).** `HydrangeaNode.promoteSessionLane(_:projectRoot:worktree:branch:
  ownerGeneration:rollBackToCheckpoint:nativePlacement:)` returns a `HydrangeaRestoreOutcome`, so
  it plugs into the resuscitator's existing `restoreWorktree` seam rather than a new `.lane` code
  source in `HydrangeaSessionResuscitator`. It freezes the lane, adopts it, and reports nil (the
  caller restores from shards) on any refusal. `finishSessionLanePromotion(_:committed:)` commits
  or aborts; an unfinished promotion is committed when the session stops being a candidate, and
  dropped (the lane rebuilt by a reset) if its adopted worktree disappears. `HydrangeaRestore.
  RestoredSession` gained a public init for it.
  - App: `AppStore.makeHydrangeaResuscitator`'s `restoreWorktree` calls
    `restoreResuscitatedWorktree` (in `AppStore+ProjectConvergence.swift`): lane first, shards
    after, logging which. The drill ports (`DrillResuscitationPorts.resuscitator(promoteLane:)`)
    take the same shape.
  - App: `wireSummary` stamps `standbyDeviceID` from the Standby Mac (nil when unset, this Mac,
    or the session moved away); `sessionWorktree` passes the same value, and `standbyCandidates`
    the summary's branch.
- [x] **L1.** Phase 4's implicit locks and applied gate: built in wave 5 (below), behind a host
  setting that is off.
- [x] **D1 (part).** `HydrangeaDrillScenario.Expectation.Kind` gained `standbyLive` and
  `standbyCoverage`, and `HydrangeaDrillCapability.liveLanes`; the codec validates them, and the
  node runner reports them pending (it moves no lane frames). `standby-has-live-lane.json` now
  states its lane liveness in those terms (regenerated deliberately; the codec fixture
  `every-kind.json` gained the two entries), and `HydrangeaDrillStandbyLaneTests` judges them on a
  committed repository with a cloned standby, a streamed mirror, the 1-op ring and the scenario's
  partitions. `withinMilliseconds`, the workload `standby` field and the three promotion scenarios
  are still to come.

**N1. Node convergence service (phases 2–3, root lanes).**
- Depends on C1–C3, D0 and M1.
- Scope: new `hydrangea/Sources/HydrangeaNode/Convergence/{HydrangeaNodeConvergence.swift,
  HydrangeaConvergenceHostDelegate.swift, LaneServer.swift, LaneClient.swift}`;
  `HydrangeaNodeConfiguration.swift`, only `treeChangeSource` and the convergence settings keys;
  `HydrangeaNode.swift`, only the delegate slot, `convergeBeforeIntegration`, `noteSessionSettled`,
  `noteIntegrationLanded` and `noteStepCheckpoint`.
- Accept when: two in-memory nodes converge a root edit in about 1 s of virtual time; the 2 s pin
  follow still catches a disconnected writer up; `convergeBeforeIntegration` keeps phase 1's
  strictly-behind semantics.

**N2. Session lanes and the standby stream (phase 5).**
- Depends on N1.
- Scope: new `…/Convergence/{StandbyRegistry.swift, StandbyStream.swift}`;
  `hydrangea/Sources/HydrangeaNode/Client/HydrangeaMirrorPolicy.swift`, only `excluding(streamed:)`;
  `…/Dispatch/HydrangeaNodePresence.swift`, only the `standbyCoverage` overlay and
  `samePresenceContent`.
- Accept when:
  - the step fence holds (a checkpoint is accepted only after its ops, events and native bytes);
  - keepalive and stall re-attach work;
  - the mirror is never written by both the stream and the coordinator;
  - coverage survives a detach and is dropped on a generation change.

**N3. Evidence and the lane code source.**
- Depends on N2.
- Scope: new `…/Resuscitation/HydrangeaStandbyEvidence.swift`;
  `…/Resuscitation/HydrangeaSessionResuscitator.swift`, only the `.lane` code source ahead of
  `.shards`.
- Accept when: the evidence helper's truth table holds (no coverage → no member; coverage at the
  wrong generation → no member; the designated standby → `designatedBackup` and `standbyCovered`);
  lane promotion falls back to shards on partial paths and a missing native copy.

**L1. Phase 4: implicit locks and the applied gate.**
- Depends on N1. Parallel to N2–N3.
- Scope: new `…/Convergence/ImplicitPathLocks.swift`; `hydrangea/Sources/HydrangeaNode/Lock/`,
  only the grant path's applied-fence check.
- Accept when: a user edit takes and ages out an implicit lock; a grant waits for the grantee's
  applied fence; a conflicting edit is parked, never applied.

**D1. Drills.**
- Depends on N2–N3.
- Scope:
  - `hydrangea/Sources/HydrangeaProtocol/Drills/HydrangeaDrillScenario.swift`: only the new
    capability, the two expectation kinds, `withinMilliseconds` and the workload `standby`;
  - `hydrangea/Tests/HydrangeaNodeTests/Drills/HydrangeaDrillNodeRunner.swift`: only the lane
    transport, git roles and the `liveLanes` declaration;
  - new scenario files `standby-has-live-lane.json`, `promotion-from-lane.json`,
    `promotion-from-lane-claude.json` and `promotion-from-lane-subsecond.json`;
  - the scenario library list.
- Accept when: all four pass under `swift test` on virtual time.

### Wave 4: the app (macOS VM)

**Wave 4 as built (2026-10-14, uncommitted).** The slice B6 needs landed: lanes beside the
worktrees, the live transcript tap, the head-advanced trigger, the app's native file, and the three
promotion drills. No wire message kind or ABI change: both corpora byte-identical (156/114 ×4),
convergence 549/0, purity unchanged (178 hits, 8 unclassified).

- [x] **Lanes beside the worktrees** (A1's sweeper half included).
  - `HydrangeaLanePlacement` (new, `HydrangeaConvergence`) names `<worktreeBase>/.lanes/<session>`;
    the node's `directoryName` now delegates to it, so app and node agree on the component.
  - App: `laneCheckoutPath(project:session:)` returns it for the local, unarchived project whose
    namespaces hold the chat's project. The base is under the git-excluded `.nucleic/`, and
    `Slug.sanitize` never yields `.lanes`, so a lane cannot collide with a chat worktree.
  - Node: a lane found under the old default `<durability>/convergence/lanes/<id>/tree` once the
    host places lanes elsewhere is removed (worktree and state) and rebuilt by a reset where it
    now belongs (`Stats.relocatedLanes`); lane state stays under the durability root.
  - **The sweeper.** No app code deletes unknown directories under a worktree base:
    `sweepArchivedWorktrees` and `InactiveWorktreeArtifactSweeper` walk only known sessions'
    worktree paths. The one place a lane could be classed an orphan is
    `GitWorktreeManager.reconcile` (`inGitNotDB`, no caller today); it now skips
    `isLaneWorktreePath` (under `<base>/.lanes/`) and is otherwise unchanged. Test:
    `WorktreeManagerLaneTests.reconcileNeverCallsALaneAnOrphan`.
- [x] **The live transcript tap** (§3.5's 50 ms). `HydrangeaLaneTranscriptTap` (node,
  `nonisolated let laneTranscriptTap`): the server bridge's `yieldBroadcast` notes every `.events`
  broadcast synchronously (`noteLaneTranscriptActivity`); a session no standby streams costs one
  set lookup under a lock. The lane service watches exactly the served sessions with a transcript
  cursor, and pumps the noted ones (transcript and native bytes) at the end of a 50 ms window on
  the node clock. The 1 s tick and the fence pump stay. Transcript RPO for a covered session is now
  one window plus RTT.
- [x] **The head-advanced trigger** (§3.1). `HydrangeaClientLifecycle.receiveNodeOwnedHydrangeaHead`
  calls `convergenceService?.noteHeadAdvanced(head, from:)` after the chain sync ran and the
  `.headAdvanced` event went out. It is `nonisolated` and only yields into a signal box; the
  service's own task follows every checkout reading that namespace at once, for project-level
  `history` and `worktreeSnapshot` heads only. A follow pass already running for the project runs
  once more when it ends (`followOnce`), so the 2 s loop is only the floor.
- [x] **D0's eager head offer: already satisfied, no code.** A local head goes out at once to
  every connected client: `HydrangeaService.announceHead` → `onHeadAdvanced` → the announcement
  ingress → `receiveDurabilityAnnouncement` → `yieldNodeBroadcast(.hydrangeaHeadAdvanced)`. There is
  no 90 s wait on the producer side; the 90 s reconcile is only the floor for missed pushes.
- [x] **The app's native file** (A2's half). `nativeTranscript(_:)` in
  `AppStore+ProjectConvergence.swift`, from a new controller lookup `hydrangeaLaneNativeTranscript`
  in `AppStore.swift` (the live controller's `nativeTranscriptURL()`, the same locator undo and
  transfer use). Its relative path is the one under the CLI's home (`projects/<dir>/<id>.jsonl`).
  Codex rollouts are not located yet (the controller's locator is Claude's), so a Codex lane
  carries no native file until the controller can name one.
- [x] **A Codex checkpoint's native cut.** `LaneAcceptedCheckpoint.nativeBoundary` is the Claude
  `NativeCut`, else the v1 checkpoint's own native position (rollout length and digest). The step
  fence now waits for those bytes, and adoption places the copy cut at them; before, a Codex fence
  did not gate on its rollout and promotion placed the whole copy. A turn-boundary promotion with
  no checkpoint naming a file places the one native copy the lane holds
  (`LaneReplica.nativeRelativePaths`).
- [x] **D1 (rest).** `Expectation.withinMilliseconds`, `WorkloadSession.standby` (a host other
  than the subject; validated) and the kind `promotedFromLane` (role and `withinMilliseconds`
  required). `Codec/every-kind.json` gained `promotedFromLane` and a `standby`; the new
  `promotion-from-lane.json`, `promotion-from-lane-claude.json` and
  `promotion-from-lane-subsecond.json` are pinned by their own suite,
  `HydrangeaDrillPromotionFromLaneTests`. Those four files are the only regenerated scenarios.
  - **The node runner** stamps the workload's standby on the owner's summary and, for such a
    session, makes the standby the one peer member with the newest copy (`standbyCovered` follows
    it); sessions without a standby keep today's inputs. Measured: refuge-1 claims at t=41 s (34 s
    after the crash at t=7: the relay's 30 s ping linger plus the 3 s standby debounce); refuge-2
    and observer-1 seize nothing; the subject steps down. The sub-second variant claims at
    t=5.3 s. §6.2's "`promoted withinSeconds 4`" ignored the relay linger, so the scenario budgets
    40 s; the 1 s figure belongs to the wired variant.
  - **The lane half** runs on the lane fake mesh: steps 1–4, step 5 half written, the subject
    cut off, refuge-1's real `promote`. Codex rolls back to step 4 (tree and rollout copy equal
    step 4's); Claude keeps the tip and places the whole JSONL. The handoff reads 0 ms on the node
    clock (no virtual time passes); the adoption's git work took 19–33 ms of wall time in a
    2-core Linux container. `promotedFromLane` stays pending on the node runner.
- Tests: `HydrangeaNodeLanesWave4Tests` (6) and `HydrangeaDrillPromotionFromLaneTests` (3 tests,
  9 cases). Linux: HydrangeaNode 641, Mesh 263, Convergence 33, Mirror 28; the B5 filtered set
  337, all with `--no-parallel` (LaneTestParallelHang). **The app half (NucleicCore:
  `laneCheckoutPath`, `nativeTranscript`, `hydrangeaLaneNativeTranscript`, the `reconcile`
  exclusion and `WorktreeManagerLaneTests`) is not yet built or run on Darwin**: the macOS VM was at
  the host's VM cap for six attempts.

**Wave 5 as built (2026-10-16, uncommitted): L1, root lanes in the app, rolling checkpoints.** No
wire message kind or ABI change: corpora byte-identical (541 of 541), convergence 549/0, purity
178/8. No `SessionController` edit.

- [x] **Root lanes: the applied marker moves with the lane.**
  - `ProjectConvergenceFollower.recordLaneApplied(writer:repoPath:floor:touched:)` writes
    `refs/nucleic/convergence/applied/<writer>` from the root lane: the whole in-scope local tree
    after the lane's first reset (`touched` nil), else the existing marker (HEAD's tree when none)
    with just the paths the lane wrote taken from disk (a removal leaves the tree). The marker
    commit's message carries `lane-floor=<ownerGeneration>.<snapshotSeq>`, the newest root pin
    phase 1 had seen when the ops applied.
  - Phase 1 reads it two ways. The replay's "local work" test compares against the marker, so
    lane-applied files are not backed up as local edits; and `replayRoot` returns the new
    `RootOutcome.supersededByLane` for a pin at or below the floor (generation first, then
    sequence), instead of replaying an older pin over lane-applied edits. A newer pin replays
    and rewrites the marker without the floor. Residual window: an op in flight when the lane
    drops, covered by a pin already seen, reaches the root with the writer's next capture.
  - `HydrangeaNodeLanes` collects what each root-lane frame wrote (`RootMarker`: full after a
    finished reset, else the touched paths), stamps the floor from
    `HydrangeaNodeConvergence.latestRootPin`, and writes once per tick on a task of its own, under
    the project's integration writer lease (`recordRootLaneApplied`). It flushes before the lane
    is discarded, at stop, and from `converge` before phase 1 looks at a root whose lane is not
    live (`rootLaneFlush`).
  - **App:** `AppStore.followsRootLanes()` answers true (kill switch:
    `nucleic.convergence.rootLanes` = false; fake-dependency tests run no lanes). Hazard tests:
    `RootLaneMarkerTests` (older pin skipped and nothing backed up; the same replay without the
    marker backs up and steps the root back; local work on top of lane files still backed up;
    full marker and removals; generation ordering).
- [x] **L1: implicit device-user locks.** `ImplicitPathLocks` (`HydrangeaConvergence`, node
  clock) and `HydrangeaNodeImplicitLockPort` over the existing lock vocabulary, no new kind:
  - **Take.** A root lane streams a changed path only while this device holds its lock, in the
    project's default-branch lock domain, as holder `user@<device>:<path>` (one holder per path,
    so a wait can be cancelled without dropping a sibling). The capture asks
    `LanePublisher.changedPaths` (a dry diff that skips apply echoes) and takes the free ones
    without waiting: `HydrangeaLockManager.wouldBlock` then `acquire` when this host is the
    authority, `hydrangeaLockAcquire` over the wire when another is, a queued answer cancelled by
    `hydrangeaLockRelease`. An agent session's lock on the file, or another Mac's user, denies it.
  - **Parked.** A denied or unanswered (fail closed) path is withheld from the capture
    (`LaneCapturer.capture(_:withholding:)` leaves its shadow untouched, so the difference is
    still there), its local version is copied to `<convergence>/parked/<project>/<ms>/`, and it
    shows in `ImplicitPathLocks.Status.parked`. It is never applied to another root. Each tick
    asks again; a path granted meanwhile is captured at once. The holder's own ops replace the
    parked file here, the root replica backing the local version up first.
  - **Age.** A hold with no edit for 60 s starts releasing; a further edit calls that off.
  - **Applied gate.** The release carries a fence, the lane's `opSeq` when the hold ended, and
    the lock goes back to the authority only once every attached follower acked it
    (`LanePublisher.allFollowersApplied(through:)`, a reset in flight counted as not applied), so
    whoever is granted the path next edits a copy that has the last edit. A follower that never
    acks releases it after 30 s (`gateTimeout`); its later reset backs up whatever it edited
    meanwhile. This is the lock-level form of the mesh ref lease's observed fence, carried by
    the existing `laneAck`, not by a new lock field: a lane `(epoch, opSeq)` is not a
    `HydrangeaHead`, and `requiredHeads` stays for landings.
  - **Not built:** the receiving side's own refusal ("apply W's op only while W holds the
    path"). The source gate and the protected replica's backup stand in for it; a refusing sink
    would have to withhold single ops from a dense `opSeq` stream.
  - **Switch.** `HydrangeaConvergenceHostDelegate.implicitPathLocks()` (default false; the app
    reads `nucleic.convergence.implicitLocks`, default off) until a status surface for parked
    edits exists. Off, every edit streams as before.
  - Finding: the app's `reconcileLocks` sweep releases any local lock holder without a controller,
    so on the authority host a `user@…` hold can be freed early. The next edit takes it again; a
    sweep exemption (AppStore.swift) is the follow-up if that shows.
- [x] **Rolling checkpoints, with no controller hook.** The owner already pumps the session's
  transcript to its standby, and `stepCompleted` is in it. `fenceCompletedSteps` (in the pump)
  fences the newest completed step it sees: flush files, native bytes and transcript, then one
  frame with a `NativeCut` built from the event (`durability.byteOffset`, the native file's
  prefix digest, `toolCallID`), `checkpointTranscriptSeq` the event's seq. Steps one pump carries
  are folded into the newest (the files are as they stand now). An event with no offset, or a
  host that cannot name the file, gives a bare fence: a turn-boundary cut with no checkpoint.
  Latency is the 50 ms transcript tap. Dormant until a backend turns `stepBoundaries` on. Codex's
  v1 `AgentStepCheckpoint` is still not produced (no rollout location in the app).
- Tests: `ImplicitPathLocksTests` (8), `RootLaneMarkerTests` (5), `HydrangeaNodeLanesL1Tests`
  (7: step fences, port over the real engine and a fake wire, locks on a root lane, locks off),
  `ProjectConvergenceTests` (3, app). Bug found by them: the local port's park-timeout branch
  released a grant that had just won the race.
- Linux (`--no-parallel`, scratch container): filtered `Convergence|Lane|Lock|Mirror` 306;
  HydrangeaNodeTests, HydrangeaConvergenceTests and HydrangeaMirrorTests 778 together, drills
  included, no scenario regenerated by this work. **Darwin: not run (VMs disabled).** CI must
  pass `swift test --filter 'ProjectConvergence|Convergence|Lane'` in the root package
  (`ProjectConvergenceTests`, `AppStoreProjectConvergenceDelegateTests`,
  `WorktreeManagerLaneTests`) and `make test-compile`. `swift build --target NucleicCore` does
  not build on Linux (GRDB's C module), so the app edits were re-read by eye.

**Still open after wave 5:**
- The Standby Mac picker UI and A3 (iOS, smoke); the status surface for parked edits (phase 6),
  which is what turns `nucleic.convergence.implicitLocks` on; the receiving-side refusal.

**Still open after wave 4 (kept as the record; L1, root lanes and rolling checkpoints closed in
wave 5):**
- **L1**, **root lanes in the app** and **A2's rolling checkpoints**: see wave 5.
- **DOC**: `docs/LIVE_PROJECT_CONVERGENCE.md` and AGENT_RESUSCITATION §10's note.
- **Codex native location**: the controller names only Claude's JSONL.

**What B6 picks up (entry points):**
- `HydrangeaNode.promoteSessionLane(_:projectRoot:worktree:branch:ownerGeneration:
  rollBackToCheckpoint:nativePlacement:)` and `finishSessionLanePromotion(_:committed:)`. Pass
  `nativePlacement` (today the app passes nil, so the native file still comes from shards), and
  `rollBackToCheckpoint: false` for Claude until the F4 follow-up spike passes.
- `AppStore.restoreResuscitatedWorktree` (lane first, shards after) is where B6 adds the `.lane`
  code source in `HydrangeaSessionResuscitator` and the verified native placement
  (`HydrangeaLaneAdoption.Adopted.nativeTranscript`).
- `HydrangeaNodeLanes.laneCoverage`, `coverageState` and `HydrangeaStandbyEvidence.members`: the
  election inputs. B6's per-session scorer replaces the Standby Mac behind
  `HydrangeaSessionWorktree.standbyDeviceID` and `Configuration.standbyDeviceID`.
- The drill runner's standby handling (`standbyDeviceID(of:ownedBy:)`, the members in
  `gateAndPolicy`) and the `promotion-from-lane*` scenarios. B6's second-path confirmation
  changes `promotion-from-lane-subsecond`'s expected timing.
- Lane placement: `HydrangeaLanePlacement.path(worktreeBase:session:)`; the adoption destination
  is on the same filesystem, so `git worktree move` is a rename.

**Left after wave 3** (kept as the record; the "as built" list above says which landed),
besides A1–A3 and DOC below:
- the app's `nativeTranscript(_:)` (it needs the controller locator in `AppStore.swift`), with A2's
  rolling checkpoints;
- `laneCheckoutPath` beside the worktrees, together with A1's sweeper exclusion;
- opting the app into root lanes once phase 1's applied marker moves with the lane (§8);
- the live transcript tap on the `HostMsg.events` fan-out (50 ms rather than the 1 s tick);
- the `hydrangeaHeadAdvanced` trigger on the follow loop and D0's `offerHeadEagerly`;
- L1 (phase 4);
- D1's `withinMilliseconds`, workload `standby`, and the three `promotion-from-lane*` scenarios
  (they need the lane transport and git roles in `HydrangeaDrillNodeRunner`).

B6 then takes over promotion: the `.lane` code source in the resuscitator, the native file from the
lane's verified copy, the second-path confirmation before promoting on a sub-second path, and the
per-session standby choice that replaces the Standby Mac.

**A1. Adopt the node service.**
- Scope:
  - `Sources/NucleicCore/AppStore+ProjectConvergence.swift`: reduce it to the delegate
    implementation and a `convergeBeforeIntegration` forwarder; the 2 s loop is deleted;
  - `AppStore.swift`: only `projectConvergenceTask` removal, the Done/archive and merge-landed
    call sites (to `noteSessionSettled`/`noteIntegrationLanded`), and passing
    `DarwinFSEventsTreeChangeSource` in the node configuration;
  - the worktree sweeper: only its `.lanes/` exclusion.
- Accept when: the app's MeshRefLease tests and convergence tests pass; a two-node fake mesh
  converges a root edit.

**A2. Rolling checkpoints, the standby picker, evidence.**
- Scope:
  - `SessionController.swift`: only a `stepCompleted` hook calling `node.noteStepCheckpoint`
    (Codex v1 checkpoint, Claude `NativeCut`), behind the existing `stepBoundaries` flags;
  - `AppStore+Evacuation.swift`: only `automaticFailoverObservations`, using
    `HydrangeaStandbyEvidence`;
  - `AppStore.wireSummary`: only `standbyDeviceID`;
  - the Hydrangea settings tab: only the "Standby Mac" picker feeding
    `designatedBackupDeviceID` → `setStandby`.
- Accept when: with a designated standby on a fake mesh, the peer appears as a member and
  `standbyCovered` is true; with none, observations equal today's.

**A3. iOS and smoke, handle-or-inert.**
- Scope: `ios/NucleicRemote` `RemoteStore` (×2) and `HostConnection`, only the inert arms;
  `nucleic-smoke`, only the decode arms.
- Accept when: `xcodebuild -project ios/NucleicRemote/NucleicRemote.xcodeproj -scheme NucleicRemote -destination 'generic/platform=iOS' build`
  succeeds.

**DOC. Phase 6 document and trackers.**
- Scope:
  - new `docs/LIVE_PROJECT_CONVERGENCE.md` (phases 1–5 as built, lane layout, op stream, phase 4
    lock rules, standby stream);
  - the B5 row and paragraph in `HYDRANGEA_PLATFORM_PLAN.md`;
  - AGENT_RESUSCITATION §10's note on standby members;
  - the knowledge graph's LiveProjectConvergence record.

### Validation

**Portable code** (P1, C1–C3, D0, M1, N1–N3, L1, D1, and S1's Linux source) is validated in a
**scratch `linux_container`** with the worktree mounted:

```sh
cd hydrangea
swift build
swift test --filter 'LaneMessages|HydrangeaTreeChange|ProtocolABIFixture|RunnerPresence|HydrangeaConvergence|LinuxInotify|HydrangeaNodeConvergence|HydrangeaMirrorPolicy|TranscriptSync|HydrangeaStandbyEvidence|HydrangeaSessionResuscitator|HydrangeaChunker|Drill'
swift test                                                    # the full SDK suite before merging
cd .. && python3 tools/hydrangea-convergence/check.py         # corpora byte-identical, 270 per tree
python3 tools/hydrangea-purity/check.py --mode warn --strict-baseline   # no new stem hits
for t in fixtures/protocol-abi hydrangea/fixtures/protocol-abi; do for v in v1 v2; do
  echo "$t/$v $(ls $t/$v/client | wc -l) $(ls $t/$v/host | wc -l)"; done; done   # 156 114 ×4
diff -r fixtures/protocol-abi hydrangea/fixtures/protocol-abi                    # prints nothing
```

**The Darwin source, the app and iOS** (S1's Darwin source, C1's app half, A1–A3) are validated in
the **macOS VM**, through `mac_vm_exec`:

```sh
cd hydrangea && swift build && swift test --filter 'HydrangeaHostSensing|DarwinFSEvents'
cd .. && make test-compile && NUCLEIC_TEST_TIMEOUT=1800 make test   # app tests via scripts/lib/run-tests.sh; never a bare `swift test` at the root
xcodebuild -project ios/NucleicRemote/NucleicRemote.xcodeproj -scheme NucleicRemote -destination 'generic/platform=iOS' build
```

Then, through `mac_vm_computer`: pick a Standby Mac in Settings ▸ Hydrangea on a two-node fake
mesh, and check that the peer's presence row shows coverage for a running chat.

**On real hardware** (owner):
- two Macs on one LAN with a designated standby;
- confirm a running chat's lane at `<worktreeBase>/.lanes/<id>` tracks edits within about 1 s;
- kill the owner (sudden-death procedure,
  [F4_TWO_MAC_PROCEDURE](../../docs/spikes/F4_TWO_MAC_PROCEDURE.md)), and record the handoff time
  and the time to first output after B6's `resume(at:)`;
- Windows `HydrangeaProtocolC` build: `./windows/build.ps1 -Target all -Test`.

**B5 is done** when all of these hold:
- every Wave 1–4 task has merged;
- the four §6 scenarios pass in `swift test`;
- the real-hardware run shows a live lane and a promotion from it.

---

## 8. Risks and open points

**The two riskiest decisions:**

1. **The op stream is a second file-sync path, held consistent only by the step fence and lane
   checkpoints.**
   - Lane ops travel outside the shard store: no new stream kind, chunks local to followers, and
     durability only through forced worktreeSnapshot checkpoints.
   - That keeps the frozen manifest schema and GC untouched, and makes promotion a rename.
   - But it means two representations of a session's files that must agree: the lane, and the
     shard chain.
   - The safeguards are:
     - the reset path compares tree SHAs;
     - adoption falls back to shards for partial paths and a missing native copy;
     - the drills assert tree equality at the checkpoint.

   A bug in the capturer's shadow (a missed watcher event that no rescan catches) would produce a
   lane that looks live and is wrong. **Mitigation:** every lane checkpoint compares the owner's
   captured tree with the follower's lane tree, carried in `LaneReset`/checkpoint frames. On a
   mismatch it forces a reset and logs the event to the mesh diagnostics, so drift is detected
   within one checkpoint interval rather than at promotion.

2. **Claude has no crash-safe checkpoint in `AgentStepCheckpoint` v1.**
   - The v1 `Boundary` enum is closed, and Claude's only boundary is the defer marker a pause
     writes.
   - B5 streams a `NativeCut` (the JSONL cut after tool result N) in place of a checkpoint. It does
     not add a v2 boundary.
   - **Whether `claude -p --resume` continues the same turn from a JSONL ending in a tool result,
     with no defer marker, is unverified.** F4 tested only the defer path.
   - **Open: a follow-up spike** (`scripts/spikes/`, mirroring F4_CLAUDE_RESUME) decides whether B6
     adds `Boundary.claudeToolResult` in checkpoint v2, with a fifth runtime-checkpoint vector and
     the decoder's version rule.
   - Until it passes, a crashed Claude session resumes from its last turn boundary even with a
     live standby. That is better than today (files and transcript are current) but is not
     mid-turn. Codex is unaffected.

**Other risks and open points:**

- **Decided (owner, 2026-10-14): a wired path in `standby-has-live-lane`.** §6.1 put a qualifying
  wired path between the subject and refuge-1 and cut it for 2 s while expecting `noTakeover`. On
  such a path B4's sub-second tier reads a 2 s cut as a death and refuge-1 takes over.
  - A 2 s cut on a qualifying sub-second path **is** a failover.
  - The scenario keeps the wired direct path out (as wave 2 did), and B4's miss tolerance is not
    raised.
  - B6 adds a second-path confirmation before promotion.
- **Root lanes and phase 1 share the root (N1).** While a root lane is live, phase 1 leaves that
  writer's root files to it. When the lane goes away, phase 1's next replay compares against its
  last applied marker, which the lane's edits have moved past, so it backs the lane's state up and
  replays the pin (which may be older). Nothing is lost, but the root can step back until the next
  pin. That is one reason the app does not opt in to root lanes yet; wave 4 should move the applied
  marker along with the lane before it does.
- **Promotion is a hook, not a code source (N3).** The resuscitator still names the restore
  `.shards`; a lane-promoted session is indistinguishable from a shard restore in its staging
  record, and the native transcript still comes from shards (`restoreNativeTranscript`), not from
  the lane's verified copy. B6 should add the `.lane` source and the native placement when it
  takes over promotion.

- **First post-freeze discriminators (§4.4).**
  - The v2 corpus was "finalized" on 2026-10-08. Adding three tags is allowed by its README, but
    it is the first such change, and both corpora move from 264 to 270.
  - **The alternative** is to multiplex lanes over an existing tag (`appRequest`/`appEvent`
    envelopes). That needs no fixtures, but it would put core SDK state inside an app-message
    channel. Rejected.
- **Presence coverage is membership without freshness (§5.1).** The election may pick a designated
  standby whose stream was already stalled before the owner died. The winner's local eligibility
  check catches an incomplete mirror; a stale lane is caught only by the checkpoint consistency
  rule. A standby that never accepted a checkpoint promotes at the turn boundary from its lane tip,
  which may be up to 15 s (the stall window) behind.
- **Lane disk cost.** Every standby-covered session costs a full checkout on its standby, plus up
  to 1 GiB of chunk cache per host. B6's scorer should weigh free disk (`diskCriticallyLow` is
  already a strain gate). E1's "pinned runners hold every project" makes this worse on runners.
- **The worktree sweeper and `.lanes/`.** If the app's orphan-worktree cleanup does not learn the
  exclusion (A1), it will delete lanes. The drills cannot catch this, because it is app code.
  A1's acceptance includes a sweeper test. *Wave 4:* no app sweeper deletes unknown directories
  under a worktree base today; `GitWorktreeManager.reconcile`, the one orphan classifier, skips
  `.lanes/` and is pinned by `WorktreeManagerLaneTests`. A future orphan sweep must reuse
  `isLaneWorktreePath`.
- **Phase 4's implicit locks change user-visible behaviour.** A device user's edit to a file another
  Mac's user is editing is now parked rather than silently replayed over. It needs the status
  surface (phase 6 UI, not in B5), or it will read as lost work. Ship L1 behind a node setting,
  `nucleic.convergence.implicitLocks`, off by default, until that UI exists.
- **Relay-only pairs get no lanes.** This matches the mirror rule (bandwidth and cost). A standby
  reachable only over the relay is never assigned. B6 should filter on a direct path.
- **The index is not streamed (§3.2).** A promoted session's staging area is rebuilt from the last
  snapshot or reset to HEAD. Document this as a known loss in AGENT_RESUSCITATION decision 7's
  list.

---

## 9. B6 (2026-10-15)

B6 took over at the entry points listed in §7's "What B6 picks up". Its plan and as-built record
is [HYDRANGEA_WARM_STANDBY_B6_PLAN.md](HYDRANGEA_WARM_STANDBY_B6_PLAN.md). What changed in B5's
surfaces:
- **Who follows.** §5.4's two sources are now three. The owner's per-session election
  (`HydrangeaStandbyElector`) names each live session's standby, and the "Standby Mac" pins it.
  A host follows a lane, and publishes coverage, when the owner's summary names it. B5's
  "this host is the configured standby" rule remains only for a summary naming nobody.
- **Relay-only pairs.** §8's "B6 should filter on a direct path" is the election's hard filter.
  Free disk is covered by the strain gate (`diskCriticallyLow`).
- **N3 is closed.** Promotion is now a code source: the resuscitator records `.lane` and places
  the native file from the lane's verified copy.
- **The wired-path decision** (§8, 2026-10-14) is built as the second-path confirmation.
  `promotion-from-lane-subsecond` now promotes about 3.3 s after the crash: the relay keeps the
  dead host's socket, so the 3 s standby debounce decides. Its budget is 4 s.

---

## 10. The parked-edit surface (2026-10-16, uncommitted)

§7 wave 5 held `nucleic.convergence.implicitLocks` back until parked edits had a place to be seen.
The place exists in the app, and the node now gives it the truth (the API as built is at the end of
this section), so Retry and Discard are on. What was built first, and the node slice that finished
it:

**Built (app, Darwin-only views; pure model in NucleicCore).**
- `ParkedEditsModel`, `ParkedEdit`, `ParkedEditsProviding` and `ParkedEditsDiskScanner`
  (`Sources/NucleicCore/ParkedEditsModel.swift`, pure and Sendable, tested on Linux: 26 model tests
  across the three operator surfaces). The model groups edits by project, newest first, and words
  each row: path split into name and folder, "set aside 12 min ago", "waiting for the lock" or
  "held by <Mac>", "asked again 3 s ago", "3 copies kept".
- `AppStore.parkedEditsProvider()` and `parkedEditProjectNames()`
  (`AppStore+ProjectConvergence.swift`, read-only). The provider is the disk scanner.
- **Panel:** `ParkedEditsPanel` (`Sources/NucleicApp/Panels/ParkedEditsPanel.swift`), a sheet
  opened from **Settings ▸ Hydrangea ▸ Devices ▸ Live sync (experimental) ▸ Parked edits…**. The
  same section has the **Lock files while I edit them** toggle, which is
  `nucleic.convergence.implicitLocks`, described as experimental. Turning it on applies from the
  next edit (`makeImplicitLocks` re-asks the delegate until it answers yes); turning it off fully
  applies after a relaunch, because the node keeps a namespace's `ImplicitPathLocks` for the life
  of the service.
- Retry and Discard are rendered **disabled** with "Available once the node exposes
  retry/discard", and the footnote says what the list cannot show.

**What the disk view can and cannot say.** The scanner reads
`<durability>/convergence/parked/<namespace>/<stampMs>/<path>`, the copies `ImplicitPathLocks`
asks the host to set aside. It gives path, project and the newest park time. It cannot tell a
parking that is still waiting from one whose lock was granted afterwards, because nothing removes
an aside copy: an edit that streamed later still appears. It knows neither the lock holder nor the
retry state. The panel says so rather than guessing.

**Next convergence slice (node API; the trace-tail worker owns these files this wave).**
1. `ImplicitPathLocks.parkedEdits() -> [ParkedEditState]` with `path`, `since` (first parked, kept
   across retries), `lastAsked` and `holder` (the device or session the denied `tryAcquire` named;
   `ImplicitLockOutcome.denied` would carry it).
2. `HydrangeaNode.parkedEdits() async -> [HydrangeaParkedEdit]` (public), over
   `HydrangeaNodeLanes`' per-namespace sets (today only the internal `implicitLockStatus(_:)`,
   whose `parked` is a bare `Set<String>`).
3. `HydrangeaNode.retryParkedEdits(namespace:) async`: reset `lastRetry` and tick now.
4. `HydrangeaNode.discardParkedEdit(namespace:path:) async`: drop the path from `parked`, remove
   its aside copies, and **re-seat** the local file to the lane's version (the shadow's copy), so
   the discarded edit is not captured again as a fresh change. This is the only verb that loses
   user work; the app should confirm it, and the aside copy should survive until the re-seat
   succeeds.
5. Remove an aside copy when its path is granted and streamed, so a disk view stays honest.
6. The app then replaces `ParkedEditsDiskScanner` with a provider over (1)–(4) and reports
   `knowsLockState`, `canRetry` and `canDiscard`; the panel and model need no change.

Also stale after this: §7 wave 5's "Switch … until a status surface for parked edits exists" and
the "Still open after wave 5" line. The surface exists and the node slice above is built; the
switch stays off by default (experimental), a product call rather than a missing piece.

**The node API as built (2026-10-16, uncommitted).** No new wire kind, no protocol change; both
corpora are byte-identical.

1. `ImplicitPathLocks.parkedEdits() -> [ParkedEditState]` (`path`, `since`, `lastAsked`, `holder`),
   oldest parking first. `since` is the first parking and survives retries; `lastAsked` moves on
   every ask (a fresh `authorize` or a retry). `isParked(_:)`, `discard(_:)` and `retryNow(fence:
   fenceApplied:)` (a tick that ignores the 2 s interval) sit beside it. `init` gained an
   `unpark:` closure, called with the paths whose aside copies stop standing for a waiting edit.
2. **Holder.** `ImplicitLockPort.holder(of:)` (default nil) is asked only after a `denied` answer.
   The node's port answers from its own engine when this host is the lock authority: another Mac's
   implicit lock reads as that device's ID (`user@<device>:<path>` unpacked), a session as its
   session ID. When another host is the authority the lock wire's decision names no holder and
   adding one would change the wire, so the holder is nil and the panel says "waiting for the
   lock". An `unavailable` answer names none.
3. `HydrangeaNode.parkedEdits() async -> [HydrangeaParkedEdit]` (public; `namespace`, `path`,
   `since`, `lastAsked`, `holder`, `copies`), newest first, over `HydrangeaNodeLanes`' per-namespace
   lock sets. `copies` counts the `<stamp>/<path>` aside copies.
4. `retryParkedEdits(namespace:) async -> Bool` resets the retry clock and ticks now; what is
   granted is captured at once. False when the node serves no locks for the namespace. The panel's
   Retry asks for the whole project, as the node does not retry one path alone.
5. `discardParkedEdit(namespace:path:) async -> HydrangeaParkedEditDiscard`:
   `.discarded`, `.notParked`, or `.laneVersionUnavailable`.
6. The aside copy is removed when the path is granted (a fresh `authorize` or a retry tick), and by
   a discard; empty stamp folders go with it.
7. The app: `AppStore.parkedEditsProvider()` returns `ParkedEditsNodeProvider` (three closures over
   1–5; `knowsLockState`, `canRetry`, `canDiscard` all true) when this Mac runs a node, and the
   disk scanner otherwise. The panel asks before a Discard.

**Re-seat semantics.** Discard puts the *lane's version* of the path back, meaning the owner's
capture shadow for it, and only then drops the parking and the aside copies:
- the shadow has a file: its bytes are rebuilt from the op ring (the chunks an earlier edit
  streamed), else from the owner's other files holding a chunk, else from `git cat-file blob
  HEAD:<path>` when its digest equals the shadow's. They are verified against the shadow's digest,
  written beside the file and `rename(2)`d over it (atomic; executable bit from the shadow). A
  locally deleted path is written back.
- the shadow has a symlink: it is recreated.
- the shadow has no entry (the lane never had the path): the local file is removed.
- the shadow's version cannot be rebuilt (a path seeded at attach, never streamed, and not in git
  at that content; or a file over the size limit with no committed copy): **nothing changes**. The
  file stays edited, the path stays parked, the aside copy stays, and the result is
  `.laneVersionUnavailable` (the panel shows no change; the edit is still safe).
The re-seat writes content the shadow already holds, so the capture that follows finds no
difference and neither streams nor parks it again. Nothing is echoed to followers.

**Known edges.** The parked set lives in memory: after a relaunch the aside copies remain on disk
but are no longer listed, and the next capture seeds from the tree as it is (the edit is then the
lane's version). `ImplicitPathLocks` is kept for the life of the service, so turning the switch off
still fully applies after a relaunch (as §10 above says). Retry is per project; Discard per path.

---

## 11. The lane tail (2026-10-16, uncommitted)

C3 defined `HydrangeaTraceTail` for B5 to carry (HYDRANGEA_TRACE_C3_PLAN §4.3); until now nothing
carried it, so a standby held only the trace's sealed segments and B7 read the step the owner died
in as `unknown(openTail)`. The owner now streams its open trace tail to a session's standby on the
lane. **No new wire message kinds and no ABI change:** both corpora are byte-identical.

**Payload.** `LaneFrame.traceTail: Data?`, one more optional field on the existing `laneFrame`
(encoded only when set; an older follower ignores the key). It is C3's `HydrangeaTraceTail` as JSON,
sealed under the lane key at the frame's `keyGeneration` like `sealedOps`
(`LaneSealer.seal(_:)`/`openTail(_:keyGeneration:)`). The tail DTO gained two additive fields,
omitted when nil or false: `afterSeq` (the producer seq its events follow with nothing between) and
`partial` (the producer held more than fitted). The trace corpus does not contain the tail, so the
trace fixtures are unchanged.

**Owner (`LaneTraceTail`, `LanePublisher.traceTailFrames`, `HydrangeaNodeLanes.pumpTraceTail`).**
- Standbys only (role `.standby`; a lease or root follower gets none), while this host produces the
  session's trace (`HydrangeaNodeTrace.laneTail`: nil when the trace is off, the session is not
  open here, or the producer is superseded).
- Each pump sends each standby a delta: the events after the last one it was sent, or the whole
  unsealed tail from its base after an attach, a new generation, or a seal past what it got.
- It rides the existing cadence: the 50 ms tap (the trace's recorded events now note the tap too,
  through `HydrangeaNodeTrace.recordedHook`, and the tap watches every session with a standby), the
  1 s tick, and before every fence. A quiet tail sends a vouch (no events, newer `liveThroughMs`)
  at most once a second.
- **Bounded:** at most 256 events and 256 KiB of event lines per frame, and one tail frame per
  standby per pump, sent after that pump's file ops, native bytes and transcript. A frame that
  leaves events behind is `partial` and vouches for nothing new.

**Standby (`HydrangeaTraceFollowedTails` in `HydrangeaNodeTrace`).** The lane follower opens the
frame (a frame it cannot open loses only the tail) and hands it to
`HydrangeaNodeTrace.receiveFollowedTail(_:projectUUID:)`.
- A frame that continues what is held appends; one that skips ahead replaces it, unjoined. A tail
  is **joined** once its base is at or below the newest seq the chain holds for its generation (or
  it starts the generation), and stays joined while frames continue it.
- The N5 reads add the tail's events past the chain and, when joined, report
  `liveThrough(ownerClock)` (`openTail` while the owner's last frame was partial); unjoined or
  absent, a replica reports `sealedThrough` as before. `liveEvents` yields followed events too.
- **Replacement:** events a replicated segment holds are dropped from the tail at the next read; a
  segment from a newer generation (a successor sealed) drops the whole tail.
- In memory only: 16,384 events per session, 128 sessions. A standby that restarts has no tail
  until the next frame.

**What it closes.** B7 (HYDRANGEA_WARM_STANDBY_B6_PLAN §7): the redo decision on a standby reads the
dead owner's tail through the same N5 calls, so a step the tail covered re-runs or asks by its
evidence; `traceUnavailable` is left for a tail that is genuinely missing (none streamed, the trace
off on the owner, a standby restart) or partial. The drill `takeover-redo-clean-tail` streams the
trace on the lane fake mesh and the standby re-runs step 5 without asking.

**Residual.** The window between the last tail frame and the crash (the cadence, 50 ms to 1 s), and
a backlog the owner had not sent (the decision then asks). A takeover whose new owner already
produces the session reads `liveThrough(now)` from its own producer; the `gap(ownerChange)` its
producer opens with keeps the dead owner's step unknown there.

**Tests (Linux).** `LaneTraceTailTests` (7), `HydrangeaNodeLanesTraceTailTests` (3),
`HydrangeaTraceFollowedTailTests` (8), `HydrangeaRedoTailTests` (4), `HydrangeaTraceTailTests` (3),
`HydrangeaDrillTakeoverRedoTailTests` (3).

## 12. One watcher per root (2026-10-21, uncommitted)

**Why.** Canary 0.10.1 (1019) ran 53 `hydrangea.fsevents` threads on a 12-core Mac at once (over
1000% CPU, about 98% of samples in the FSEvents callback: `deliver`, `isGitInternal`,
`relativePath`), and a fresh launch had 21 within two minutes. Each `changes(under:)` opened its own
stream and queue. Convergence capture watched every project root and every live session worktree,
and lanes watched every served subject again. Worktrees live inside the root
(`.nucleic/worktrees/...`), so one change reached several streams. Each stream used `NoDefer`, ran a
stat per event, delivered `.git/` before filtering it, and buffered without bound. Ingest then ran
`git check-ignore` once per batch. A checkout, repack or burst of new worktrees therefore cost
events × watchers, and the backlog kept the CPU busy after the burst ended. The paths also arrived
as bridged `CFString`s (`UseCFTypes`), so every prefix and `.git` check went through the bridge.

**The registry (`HydrangeaTreeWatchRegistry`, HydrangeaConvergence).** It is the
`HydrangeaTreeChangeSource` the app hands the node (`AppStore.sharedTreeWatchRegistry`), so capture
and lanes share it. The platform sources are now backends (`HydrangeaTreeWatchBackend`,
HydrangeaProtocol). They only watch; the registry does the rest, the same on every platform.
- **One stream per distinct root.** The registry watches the smallest set of roots that covers every
  subscriber. A subscriber inside a watched root is served from that stream by path prefix. A
  broader root adopts the narrower streams, which keep delivering for a 1 s grace while it arms;
  duplicates coalesce. An unsubscribe re-plans after 250 ms, so a teardown re-plans once.
  Convergence subscribes roots before worktrees (sorted), so startup never opens a worktree stream
  only to fold it in.
- **One delivery queue** (`hydrangea.treewatch`): every FSEvents stream is scheduled on it. Linux has
  one inotify reader thread (`hydrangea.inot`) polling every watch's descriptor.
- **Filter, coalesce, then stat.** Each event is routed to the subscribers it falls under. `.git`
  components (byte-wise, the same answer as `isGitInternal`), `excludedPrefixes` and, when asked,
  nested watches are dropped before anything is buffered. What remains goes into a per-subscriber
  set: one entry per path, FSEvents flags ORed. After the 50 ms window each path is looked at once
  (`access(2)`, and only for an FSEvents flags hint; inotify names the kind), and the subscriber
  gets one batch.
- **Bounded.** More than 4,096 pending paths in one window is a **burst**: the buffer is dropped and
  the subscriber gets one `.rescan`, so it rescans rather than replays. Its stream holds one batch
  (`bufferingNewest(1)`). A batch arriving while the consumer still holds one is merged into it, or
  becomes a `.rescan` past the bound (`HydrangeaTreeChangeDelivery`).
- **Nested trees.** `HydrangeaTreeWatchOptions.excludesNestedWatches`, which capture and lanes both
  set, leaves another watch's tree under this one out of this stream. A nested working tree is its
  own repository, and the root's capture never reads its files through git. Before, those events
  reached `git check-ignore` and were dropped there (`.nucleic/` is in `info/exclude`). A worktree
  base outside `.nucleic` was not excluded and woke the root's capture for nothing.
- **`check-ignore`.** One `git check-ignore --stdin -z` per root at a time
  (`HydrangeaCheckIgnoreBatches`). Paths that arrive while it runs join the next one. NUL-separated
  both ways, so no path is quoted or split.

**FSEvents flags.** Latency stays 50 ms. `NoDefer` is dropped: it only delivered a quiet spell's
first event at once, one extra wakeup per burst that the window absorbs anyway. `UseCFTypes` is
dropped: paths arrive as C strings and are matched on bytes. `<root>/.git` is excluded in the kernel
(`FSEventStreamSetExclusionPaths`). `IgnoreSelf` exists (`ignoresSelf`) but is off. The trees we watch
are written by other processes (agents, git and builds are child processes, which IgnoreSelf does
not filter). The app's own in-process writes into watched trees are rare and their capture is wanted:
a materialization, a resuscitation restore, a root lane applied to a checkout. The trees written
mostly in-process, standby lane checkouts, are followed, not watched. The flag is per stream, so
turning it on would apply to every subscriber of that stream.

**Semantics kept.** Consumers see the same `HydrangeaTreeChange` values: one change per path per
batch (the newest kind, FSEvents flags resolved against the disk as before), and `[.rescan]` when
anything was lost. A rescan batch no longer carries paths beside it; both consumers already took a
rescan as the whole tree. `changes(under:)` on a platform source alone is one unshared stream, for
tests.

**Diagnostics.** `HydrangeaTreeWatchRegistry.diagnostics` reports watchers (streams), retiring
streams, subscribers, buffered paths, dropped bursts, coalesced batches, events, batches, stats, and
the queue's busy time (total and the longest single call). The app logs it as a `TREEWATCH` line
(`os` category `tree-watch`) after activity: at most once a minute, or 5 s after a new burst.
`AppStore.treeWatchDiagnosticsLine()` hands the same line to a CPU-runaway report's "Watcher counts".

**Measured.** Darwin, real FSEvents, a debug build, a root with 20 nested worktrees and a
10,000-file burst (`TreeWatchRegistryDarwinTests`):
- Before (one unshared stream per tree): 21 streams, 1,924 batches.
- With the registry: 1 stream for 21 subscribers, 969 batches, queue busy 1.2 s in total with the
  longest call 7.6 ms, and 0 `.git` events from 2,000 object writes.
- Process CPU above a no-watcher baseline was 0.84 s before and 1.38 s with the registry. That run
  already had C-string paths, but not the `memcmp` prefix checks, the byte `.git` check or `access`
  for the stat, which came after it. Darwin has not been re-measured since. In this test the
  consumers keep up, so the old shape's backlog never formed.
- On Linux (debug) the same routing, 20,000 events past 21 subscribers, takes 0.15 s of queue time
  (`routingABurstPastTwentyOneSubscribersStaysCheap`).

**Tests.** Linux: `TreeWatchRegistryTests` (nested-root dedupe and adoption/split, prefix routing and
nested exclusion, coalescing with stat-after-window, overflow burst, consumer-behind merge, rescan
fan-out, unsubscribe leaves nothing, report pacing, check-ignore batching and `--stdin -z`, byte
helpers), `LinuxInotifySharedReaderTests`, `HydrangeaNodeConvergenceSharedWatchTests`. Darwin:
`TreeWatchRegistryDarwinTests`. App: `TreeWatchDiagnosticsTests` (Darwin-only target).

## 13. LaneCapturer scope cost (2026-10-24, committed in 0be5f01d8)

**Why.** Canary 1020 wrote three CPU-runaway reports (9.6, 5.6 and 5.3 cores; 16–17 worker threads at
about 0.9 cores each, one set spinning about 45 minutes) with one stack: `LaneCapturer.list` →
`walk` → `String.hasPrefix` / `_stringCompareSlow` / `NSPathStore2` / the NFC normalizer. `walk`,
the fallback when `git ls-files` fails or exceeds its 120 s timeout, tested every enumerated file
against the whole scope (files × scope comparisons) on NSString-bridged paths and stat-ed each file
before the scope check, while one capture per served lane ran in parallel.

**What changed (output identical to before in every case).**
- **`LaneScopeMatcher`.** The scope is held as a `Set` and each path's ancestor chain is tested, so
  the cost is the path's depth, with answers identical to the old predicate (trailing-slash and
  Unicode entries included). `capture` and `changedPaths` build one per call.
- **`walk`.** Converts enumerated paths to native strings once, checks scope before any `stat`, and
  skips an out-of-scope subtree that is not an ancestor of a scope path. It calls
  `skipDescendants()` only on directories: on Darwin `NSDirectoryEnumerator.skipDescendants()` on a
  regular file aborts the rest of that directory's enumeration (found by the macOS run; the
  existing `.git`-file branch had the same hazard).
- **`list`.** Sends the scope to `git ls-files` in chunks of at most 64 KiB (`ls-files` has no
  `--pathspec-from-file`) under one 120 s budget. More than 8 chunks or a failed chunk falls back to
  a single unscoped `ls-files` filtered in memory by the same matcher, logged once (`LANELIST`,
  category `lanes`); only if that fails does it walk.
- **`LaneCaptureGate`** (default 3, shared) bounds simultaneous captures in
  `HydrangeaNodeLanes.capture`.

**Tests.** `LaneCapturerScopeTests` (13): the matcher and walk equal the old predicate and old walk
across edge cases and symlinks; scope before stat and out-of-scope subtrees not entered; an
out-of-scope file does not hide in-scope siblings; cost bounds (matcher under 2 s, walk under 3 s
where the old code took about 10 s and 11 s); chunking; a 5,000-pathspec list goes through git (an
ignored in-scope file is excluded, which a walk would list); an oversized scope and a failing git
fall back as designed; the gate admits at most N. A 20,800-file tree with a 5,000-path scope walks
in 0.19 s (was 11.2 s). `HydrangeaConvergenceTests` 90/90, purity 180/8. Darwin: the
`LaneCapturer|Lane` filter passes 13/13 after the `skipDescendants` fix.

**Related lanes fix (df6733f79).** Two `HydrangeaNodeLanesL1Tests` failed deterministically on macOS
only: `removeAsideCopies` compared path lengths to decide how far up to delete, and under
`/var/folders` `contentsOfDirectory(at:)` returns `/private/var` URLs, so the climb deleted the
namespace root itself. It now compares resolved, standardized paths and stops when the parent is no
longer beneath the resolved root. The applied-marker test polls `git ls-tree` until the marker
lands (`tick()` starts the marker write in a detached task that `settle()` does not await) and
surfaces `recordLaneApplied` errors instead of `try?`. Product canonicalization was not at fault.
