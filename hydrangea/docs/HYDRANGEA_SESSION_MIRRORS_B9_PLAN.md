# B9: Session worktree mirrors on every holding Mac

Status: PLANNED, 2026-11-01 (revised after review); W0 LANDED 2026-11-02 (`748c70cbb`); W1 LANDED 2026-11-03 (`9a26a29fc`, dark by default); W2 PARTLY LANDED 2026-11-04 (`47fedd206`); W3 LARGELY LANDED 2026-11-05 (`5618f38a5`), switch default off (owner, 2026-11-10: it flips to default on in the build after the two-Mac mirror drill passes; the owner runs the drill on 1040, see open decision 3). Scouted read-only at `nucleic/tidy-coral-lynx-jkxd` `4255302d2`; nothing
built. Tracker note: the tracker's B9 row is currently "Drills for B2–B8" (`PLAN:529`, `:940`, `:2065`); see decision 10.

Every Mac holding a project keeps a live, read-only mirror of every live session worktree of that project at the session's real
path. B5 session lanes gain one follow role, `mirror`, served by the owner to any paired direct Mac with the project and its key.
Followers enumerate from the resuscitation ledger they already keep, so there is no new message kind or live view. The B6 standby
stays the one promotable copy. A mirror is a registered, locked, detached worktree that takes tree ops only and backs up local
edits before overwriting them, under caps below the standby's. Five waves (W0, W1–W4), ~21 eng-days, twelve owner decisions.

> **Owner decision (2026-11-01).** "Every Mac that holds a project keeps a LIVE copy of every live
> session worktree of that project, at the session's real path (`<project>/.nucleic/worktrees/<slug>`),
> regardless of which Mac runs the session."
>
> Trigger: on octopus the owner looked for atlas's ivy session worktree `humble-velvet-bison-cknl`
> under `~/.nucleic/control/ivy/.nucleic/worktrees/` and in the ivy root checkout, and found nothing. The
> cause is undiagnosed (W0).

**History.** KG `LiveProjectConvergence` obs 3393 and 3395 (2026-10-03) checked other hosts' chat worktrees out "on demand"; B5
built "the standby's live copy" (`PLAN:712-713`). This makes it "live at the real path"; the host still wins.

---

## 1. Goal and non-goals

**Goal.** Every Mac M holding project P keeps each live session S of P owned elsewhere at `<M's worktree base for P>/<slug(S)>`,
about 1 s behind the owner on a direct LAN (B5 cadence, `HydrangeaNodeLanes.swift:113-114`), caught up after outages, with `git
status` showing S's uncommitted state. Cost is bounded; no mirror slows the standby. The §3.6 bounds are proposed defaults; where
they refuse what the literal decision asks (≤ 32 lanes per Mac, ≤ 4 mirrors per session) they are exceptions to it (owner step 4).

**Non-goals.** iPhones never hold worktrees (mirrors go to `PeerKind.mac` only, `PeerTypes.swift:10-15`). Sessions owned by a
cloud runner are not mirrored (hydrangead never advertises the bit); a runner that needs files borrows them through an unchanged
C5 lease. Sessions running in the project root or the nvrsion trunk are not mirrored (§3.2). Mirrors are never promoted, root
checkouts are untouched, and there is no write-back, no new wire kind and no new live view. Approvals and input stay with the owner.

## 2. Current behaviour (verified at 4255302d2)

**File key.** Node: `hydrangea/Sources/HydrangeaNode/{Convergence,Resuscitation}/`; `Lane*`:
`hydrangea/Sources/HydrangeaConvergence/`; `LaneMessages`, `LaneFollowerPolicy`, `HydrangeaTreeWatchBackend`:
`HydrangeaProtocol/Convergence/`; `WireMessages`, `OutboundByteBudget`, `PeerTypes`: `HydrangeaProtocol/Sync/`; app:
`Sources/NucleicCore/`; Mesh Viewer: `Sources/NucleicApp/Panels/MeshViewer/`. B5, B6, PLAN, S =
`hydrangea/docs/HYDRANGEA_{CONVERGENCE_B5,WARM_STANDBY_B6,PLATFORM,SHARED_STATE_S}_PLAN.md`; INCIDENT =
`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md`; ABI README = `hydrangea/fixtures/protocol-abi/README.md`.

**Serving.**
- Session lanes go only to the designated standby asking as `.standby` (the summary's `standbyDeviceID`, else the Standby Mac pin)
  or to a lease grantor or holder asking as `.lease`. Everyone else gets `notDesignated` (not a decode error, so the connection
  survives). Control scope is required and the relay is refused (`HydrangeaNodeLanes.swift:624-653`, `:625`, `:523`; doc
  `:108-112`). Root lanes go to any paired direct peer (`:657-663`), and unknown roles are served as `.follower`
  (`LaneMessages.swift:60-74`).
- The owner serves its capturable sessions: a live controller, not finished, interrupted, errored or archived, with a worktree and
  a branch (`AppStore+ProjectConvergence.swift:211-227`; `AppStore.swift:25508-25553`; `CoreIdentifiers.swift:276-281`). Others
  end with `sessionGone` (`HydrangeaNodeLanes.swift:1454-1470`), and a clean idle chat has no controller after an owner relaunch
  (`AppStore.swift:4994-5004`, `:25517`).
- A lane is watched only while followed, plus 30 s (`:112-115`, `:155-157`, `:1495-1501`). B6 gives a live session a standby only
  if an always-on or AC peer qualifies (`HydrangeaStandbyElection.swift:4-6`).
- Orchestra workers inherit the supervisor's path and branch (`AppStore.swift:14765`, `:14813`): separate sessions on one tree,
  each with its own standby (`AppStore+ProjectConvergence.swift:124-136`). nvrsion sessions all share `<root>/.nucleic/trunk`
  (slug `trunk`; `AppStore.swift:14719-14724`, `:14800`; `Project.swift:215`), and a session without a worktree runs in the
  project root (`AppStore.swift:14765`). Transfer treats both as non-transferable (`docs/MESH_TRANSFER.md:411`).

**Following and placement.**
- `desiredFollows` takes standby follows for candidates designating this host, then leases, then roots
  (`HydrangeaNodeLanes.swift:2475-2509`; `HydrangeaConvergenceHostDelegate.swift:79-83`). Candidates are the resuscitation ledger
  (`AppStore+ProjectConvergence.swift:105-122`), folded from connected peers' sidebar lists (`PeerClient.swift:268-273`,
  `:2488-2489`; `AppStore.swift:27962-27986`). A session stays while unmoved, unarchived and owner-stamped, so finished and
  errored ones count as live, and a disconnected peer's stay indefinitely (`HydrangeaResuscitationLedger.swift:66-101`). An
  opted-out project publishes no stamp (`AppStore+Resuscitation.swift:18-25`; `AppStore.swift:27880-27891`).
- Misses are silent: `replace` and `elect` log only changed answers, so a session that never had a standby never appears
  (`HydrangeaStandbyAssignments.swift:28-39`; `HydrangeaNodeConvergence.swift:591-597`); miss reasons are "Diagnostic only"
  (`HydrangeaStandbyElection.swift:106-110`); `open()` fails silently without a lane key (`:2596-2599`).
- Unstaged lanes live at `<worktreeBase>/.lanes/<session>`, read-only: "a local change is overwritten by the next op"
  (`AppStore+ProjectConvergence.swift:229-243`; B5 `:471-482`, `:492-493`). An elected standby stages at `<worktreeBase>/<slug>`
  (the branch minus `nucleic/`, else the session ID) under `nucleic.resuscitation.stageAtFinalPath`, default true
  (`AppStore+ProjectConvergence.swift:245-297`, `:256-258`; `HydrangeaNodeLanes.swift:3165-3221`). The pin fallback never stages
  (`:3175`). A path holding a tree the lane did not create is "taken", and the lane follows unstaged (`:3195-3202`; B6
  `:604-609`). `staging.json` is written before the tree (`:3209-3212`). The lane becomes a linked, detached worktree once its
  base is local (`:3031-3049`).
- Demotion sets a staged lane down, and it goes stale (`HydrangeaNodeLanes.swift:2527-2546`, `:3337-3353`; B6 `:660-665`). An
  arriving transfer makes the lane yield (`HydrangeaStagedLaneYield.swift:24-50`; `:3390-3419`), then runs `git worktree add`
  (`HydrangeaTransfer/TransferRepository.swift:147-164`; `docs/MESH_TRANSFER.md:410-415`). Projects are per-device, matched by
  `ProjectDescriptor.matches` (`docs/MESH_TRANSFER.md:312-318`).
- `laneCoverage` counts every non-lease lane (`HydrangeaNodeLanes.swift:3056-3085`); `promote` refuses only `.lease` (`:3462`).

**What a follower gets, and the cost.**
- All followers get tree ops and native ops, which sit in the ring (`LanePublisher.swift:394-410`) and count against its 64 MiB
  inline (`LaneOpLog.swift:75-91`). The transcript, trace tail and checkpoints go to `.standby` only (`:302`, `:459-471`;
  `HydrangeaNodeLanes.swift:2675-2678`). The native tail is shared: any follower's reset restarts it at offset 0 for all
  (`:1444-1449`), `pumpSession` reads the native file whenever the session has one, and polling waits while any parked outbox is
  full (`:1264-1285`).
- Each follower queues at most 4 frames, and bytes are reserved before a frame is produced. A refused follower is parked and
  caught up from the ring (`:1228-1248`; KG `HydrangeaNodeLanesOutbox` obs 4869-4875); one that falls out of it (4,096 ops or 64
  MiB, B5 `:395-396`) gets a budget reset (`LanePublisher.swift:727-731`). The budget is 256 MiB per peer and 1 GiB per process
  (`OutboundByteBudget.swift:21-39`); 3 captures run at once (`LaneCapturer.swift:867-869`).
- A reset is an in-band listing at the ring tip: only differing paths are rewritten and only chunks the node's one cache lacks are
  fetched (1 GiB LRU; keyed by the project key) (B5 `:1053-1058`; `LanePublisher.swift:327-373`; `LaneReplica.swift:596-601`;
  `HydrangeaLaneKey.swift:21-33`; `LaneChunkCache.swift:3-9`). This repo has 5,464 tracked files, 89.5 MiB, about 5,500 chunks and
  a ~1.8 MiB listing (`LanePublisher.swift:361`); its 1.22 GiB of packed objects are shared by linked worktrees.

**Conflict policy.**
- `.projectRoot` lanes are `.nonDestructive`; `.session` and `.lease` lanes are `.destructive` (`LaneFollowerPolicy.swift:24-34`).
  Only root lanes read the node's `followerPolicy` closure, which is keyed by subject only (`HydrangeaNodeLanes.swift:81-87`,
  `:2615-2623`). Root-lane destructive apply stays paused (owner decisions 2026-10-25 and 2026-10-28; `PLAN:2008-2010`; KG
  `LaneFollowerPolicy` obs 4787).
- Replicas have three modes (`LaneReplica.swift:170-214`). `backupRoot`: "the host wins, keeping a backup of the local version".
  `parkRoot` keeps the local version and sets the lane's aside, as the staged standby does (`HydrangeaNodeLanes.swift:3214-3217`;
  B6 `:616-626`). With neither, the tree is the replica's own (`:2612-2614`). Under `backupRoot` a changed local version gets a
  verified, unique backup first, and a failed backup blocks the apply (D6; `LaneReplica.swift:1165-1243`, `:1055-1061`,
  `:1592-1593`). "Changed" means the disk differs from the replica's entry or the path is in `seededPaths` (`:1209-1233`);
  `adoptBaseline(replacing: true)` clears `seededPaths` (`:406-411`), and `seed()` does nothing once entries exist (`:374`,
  `:395-396`).
- Ops apply strictly in `opSeq` order (`:609-638`). Fences compare bookkeeping, not the disk (`:100`, `:658-659`), so a local edit
  that no later op touches goes unnoticed. Neither side seeds from a degraded listing (`HydrangeaNodeLanes.swift:606-610`,
  `:2642-2646`); still open: a clean but empty listing in a fresh publisher seeds an empty shadow (KG
  `LaneDegradedObservationDeletes` obs 4820-4824), and an empty listing always has the same tree ID (`LaneOp.swift:185-197`).

**Watchers and sweepers.**
- Root watches exclude only nested watches (`HydrangeaNodeLanes.swift:1526`; `HydrangeaNodeConvergence.swift:406`;
  `HydrangeaTreeWatchBackend.swift:6-14`). Lane trees are not watched, so writes into a staged tree under
  `<root>/.nucleic/worktrees` reach root subscribers, and a registry overflow becomes a whole-root rescan
  (`HydrangeaTreeWatchRegistry.swift:17-21`).
- The archived-worktree sweep reclaims an archived, moved-away row's worktree (commits WIP, pins refs, removes the tree, maybe the
  branch), and the tombstone keeps `worktreePath` = `<base>/<slug>` (`AppStore.swift:18284-18304`;
  `WorktreeManager.swift:1612-1724`). `InactiveWorktreeArtifactSweeper` cleans artifacts at any row's path (`:52-69`). A transfer
  discard runs one `git worktree remove --force` and throws if the directory survives
  (`HydrangeaTransfer/TransferRepository.swift:166-174`); `LaneWorktree.remove` is the same one `--force`, then deletes and prunes
  (`:127-134`), and a locked worktree survives it. `WorktreeManager.reconcile` has no caller (`:1962-1987`). Sandboxes (control
  and per-session containers, VMs) mount the whole worktree base read-write (`SessionController.swift:1580-1588`, `:1625-1628`,
  `:707-711`).

## 3. Design

### 3.1 Roles

| Role | Who | Follows as | Receives | Promotable |
|---|---|---|---|---|
| Owner | the Mac whose stamp the session carries; the single writer | (serves) | | it is the session |
| Standby | B6's per-session election, unchanged (`HydrangeaStandbyElection.swift:58-64`, `:166-192`) | `.standby` | ops, native file, transcript, checkpoints, trace tail | yes, the only one |
| Mirror | every other Mac holding the project and its key | `.mirror` (new) | tree ops | no; never coverage |

- **Precedence.** One role per Mac per session: standby, then lease, then mirror. A C5 grantor's `.lease` checkout keeps its role
  (`HydrangeaNodeLanes.swift:688-715`); a mirror whose session gets a lease here reopens its replica with the lease's options
  (options are fixed at `open`, `:2596-2636`; a role change does not reopen, `:2558-2565`) and drops its drift sweep (the
  write-back lane owns divergence, C5 P8). A pin-fallback standby never stages but keeps a final-path tree it already mirrors; the
  demotion test (`:2528`) becomes "staged and neither elected standby nor mirror".
- **Switches keep the tree and cursor, not the native file.** Mirror → standby reopens the replica on the same tree and state with
  standby options (journal, `parkRoot`, native staging). But mirrors get hollow native ops (§3.3) and a cursor resume never
  restarts the native tail (`:1444-1449`; `LanePublisher.swift:303-318`), so the first `nativeAppend` at offset N would zero-fill
  a missing file (`LaneReplica.swift:1147-1158`), which `stageNative` hands to the CLI (`HydrangeaNodeLanes.swift:3259-3300`; a
  Claude promotion uses it as is, `HydrangeaSessionResuscitator.swift:329`). So the owner restarts the native tail for any
  follower that becomes `.standby` from `.mirror`, or holds no native copy: it gets `nativeReset` and the whole file, paced as on
  a reset. Standby → mirror replaces B6's set-down, keeps the tree and deletes the lane's native copy.
- **Re-seeding** (a switch after a standby parked edits, an owner retarget, the drift sweep) goes through a new
  `LaneReplica.reseed(_ listing:)`, not the `adoptBaseline(replacing:)` of `retargetLeaseFollow`
  (`HydrangeaNodeLanes.swift:733-759`), which marks local versions as the replica's own, so `backUp` finds no difference and the
  reset overwrites them with no pre-image (right for a lease, which "discards whatever the interrupted step left"). `reseed` takes
  the listing as entries and adds to `seededPaths` every path whose disk version differs from the old entry, or that the replica
  did not know, so `backUp` treats it as a local version (`LaneReplica.swift:1210`). It drops the cursor; the next reset backs
  those up and writes the owner's.

### 3.2 What a mirror is
- **Placement and git.** The final path, by the resuscitator's slug rule; `standbyStaging(…, role:)` returns no native placement
  for a mirror, so nothing lands in a CLI home. With `stageAtFinalPath` false mirrors go to `.lanes/` like any unstaged lane.
  State is shared with the standby in `<convergence>/staged/<session>/` (`staging.json` gains a node-local `role`), so a switch
  moves nothing. It is a registered, linked, detached worktree (the existing attach), locked with `git worktree lock --reason
  "nucleic mirror of <owner> session <id>: read-only; local edits are backed up, then overwritten"`. Registration makes `git
  status`/`git diff` show the session's uncommitted state (the owner's use case) and allows in-place transfer adoption. The lock
  keeps `prune` off. The node unlocks before every removal, yield, set-aside, promotion and adoption, and on a switch to standby
  or lease: `git worktree add` refuses a path still registered as a missing but locked worktree, so an arriving transfer would
  fail (`TransferRepository.swift:160`).
- **Which sessions.** Not mirrored: a session whose `worktreePath` is the project root or the nvrsion trunk. For the rest the
  owner serves `.mirror` for one session per distinct `worktreePath`: the one with no `workerParentSessionID`
  (`WireMessages.swift:914-919`), then the earliest `createdAt`, then the lowest ID; it refuses the rest, and the follower applies
  the same order. Orchestra workers share their supervisor's mirror.
- **Read-only marker.** The lock reason, the `staging.json` role, and an app guard: no local chat, agent, setup script or terminal
  run starts with its cwd in a mirror. A peer session's row shows "Mirrored here · read-only" with Reveal in Finder. No file is
  added and no mode bits change (decision 5). Sandboxes mount the whole base read-write (§2), so an agent can write into a sibling
  mirror (decision 11); that write is overwritten, with a backup.
- **Local edits** (by the user or a local agent): the host wins, with a backup. The replica opens `.destructive` with `backupRoot
  = <convergence>/mirror-backup/<session>/`. The next op on the path, a reset, or the drift sweep (§3.7) backs up the local
  version (verified, `<ms>-<opSeq>-<uuid8>/<path>`, `LaneReplica.swift:1386-1388`), then writes the owner's. A failed backup
  blocks the apply and holds the cursor (D6). Backups are pruned after 14 days or past 1 GiB (decision 8); the Mesh Viewer counts
  them and the parked-edit panel lists them. The alternative is B6's adopt-and-park (decision 1). Untracked, unignored files (a
  non-ignored `.env`) replicate to every holding Mac. No `PendingReconcile` appears (that is `.nonDestructive`'s unapplied
  intent), except when an operator discards a blocked apply (`.backupFailed`, `LaneReplica.swift:909-915`).
- **Collisions.** B6's rule stands: the node never adopts a tree it did not create, so a mirror whose final path is taken lives at
  `.lanes/<session>` and logs why; and never while the session has an active transfer record. The exception (W4) is a registered
  worktree of this project whose local row is the same session, tombstoned (moved away, or superseded after a failover), adopted
  through `reseed` so each local difference is backed up before the first reset (obs 3395; `docs/MESH_TRANSFER.md:399-401`).
- **Sweepers.** The archived-worktree sweep, the artifact sweeper and the transfer discard skip any path the node holds as a
  staged tree, through a new query `stagedTreeOwner(path)`. When a mirror takes a tombstone row's path, the row's `worktreePath`
  is cleared. (`WorktreeManager.reconcile` has no caller, so exempting it is moot.)
- **Lifecycle.** A *live* session (idle, running, awaiting input or approval) is followed. A *finished, interrupted or errored*
  unarchived one answers `sessionGone`: the mirror keeps its last state and the follower re-attaches when the summary's
  `updatedAt` or status changes (§3.7); W3's settled mirroring (decision 6) serves it from a new `mirrorWorktree(id)`, finishes
  the reset, sends `stop` and keeps the tree. *Archived* or out of the ledger: set down, then removed after a drift comparison
  (§3.7); a tree that differs from the replica is moved aside whole to `<convergence>/mirror-set-aside/`
  (`HydrangeaNodeLanes.swift:3355-3388`; today only if the lane parked something, `:3360`, which a `backupRoot` mirror never
  does). *Moved*: the source's tombstone (`movedTo` set) drops the session from the ledger before the destination lists it
  (`HydrangeaResuscitationLedger.swift:81-89`), and the same tick sets the staged follow down and collects the tree
  (`HydrangeaNodeLanes.swift:2527-2545`, `:2550`, `:3346-3353`). So a mirror whose session left by a move stays set down up to 10 min, keyed to the `movedTo` device, and retargets in place with one reset when that device lists it, else is removed; an
  evacuation is N such moves, under the reset caps. *Transfer here*: W1 yields and the arrival checks out fresh; W4 freezes the
  lane after the bundle fetch, runs `reset --mixed <branch>`, and attaches the branch in place if `git status --porcelain` is then
  empty (B6 `:646-654`), else yields. After a *promotion* the other mirrors retarget in place; a returning superseded owner
  becomes a mirror (W4). *Owner offline*: the tree stays.
- **Resuscitation here.** The resuscitator keeps a tree at the target path only if `stagedLane(session)` names it, else discards
  it as a crashed attempt's leftover (`HydrangeaSessionResuscitator.swift:306-316`), which fails on a locked tree. So
  `stagedTree(session)` reports a mirror's tree: the resuscitator neither adopts it (`promote` refuses `.mirror`) nor treats it as
  a leftover, and calls `yieldStagedLane`, which unlocks, then removes or sets the tree aside. Before discarding any path it asks
  the node to yield whatever staged tree occupies it. A worker resolves to its supervisor's mirror, so it takes this path too.

### 3.3 Serving rule (owner)
- **Authorization.** `resolve` gains a `role == .mirror` branch (`HydrangeaNodeLanes.swift:634-653`), gated by a new environment
  port `mirrorEligible(session, projectUUID, peer)` (default: refuse). It says yes only when the switch is on, the project is not
  opted out, the peer's card says `kind == .mac` and holds the project (descriptor match) and its key generation (the election's
  checks, `HydrangeaStandbyElection.swift:181-189`), the session owns its worktree (§3.2), and the caps hold (else `end:
  overloaded`, `LaneMessages.swift:258`). Direct path, control scope and the relay rule stay (`:523`, `:625`). `.mirror` joins
  `LaneFollowRole.known` (`LaneMessages.swift:73`), so the publisher keeps the role (`LanePublisher.swift:298`).
- **Tree ops only.** No transcript, trace tail or checkpoints. Native ops go *hollow*: the record and `opSeq` stay, the bytes are
  stripped before `LaneSealer.split`, and the frame is admitted at the hollow size, so they never fill the ring. The mirror's
  replica opens with `ignoresNativeOps`, so a hollow op is a no-op that keeps its `opSeq` (today's replica would write a sparse
  file, `LaneReplica.swift:1147-1158`).
- **Native tail.** Polling runs only while a `.standby` or `.lease` follower is attached, so a mirror-only lane never reads the
  native file. Reset counting is per role (today one publisher-wide count, `:1444-1449`): only a `.standby` or `.lease` reset
  restarts the tail. No mirror can delay the standby or evict tree ops a parked mirror needs.
- **Admission ceiling.** A mirror frame is admitted only while the follower device's charge is under 32 MiB per peer and 128 MiB
  per process, an eighth of each budget. It is its own refusal class: no budget wait, checked before a budget grant is spent
  (`:1861-1869`), retried by the 1 s backstop (`:1504-1509`). A refused mirror parks and replays (or resets).

### 3.4 Following rule and the session list (follower)
- **Source: the resuscitation ledger, unchanged.** It carries session, owner, generation, project UUID, branch and standby for
  every stamped session of connected and disconnected peers, finished and errored ones included (§2). Unsettled sessions rank
  first, then most recently updated, before the 32 cap applies.
- **Enumeration.** After standby, lease and root follows, `desiredFollows` adds each remaining candidate as `Desired(role:
  .mirror)` when another Mac owns it, a local project holds it (`repo != nil`) with its key, it survives the worktree dedupe and
  caps, and mirrors are on. The node-local `HydrangeaStandbyCandidate` gains optional `worktreePath`, `workerParentSessionID`,
  `settled`, `createdAt` and `updatedAt` from the summary.
- **Whom it asks.** Only owners whose welcome advertises the new `WireCapabilities.canServeLaneMirrors`, set from the owner's
  switch. A `notDesignated` answer to a mirror follow backs off 10 min.
- **Start rule.** Immediately, within the caps, most recently updated first (decision 2); with seeding (W2) an unedited session
  costs one local checkout plus a ~2 MiB listing. The summary carries `diffStat` (`CoreIdentifiers.swift:325-337`; set at
  `SessionController.swift:3457-3462`), so `diffStat.filesChanged > 0` is a "first edit" gate, offered as decision 2's
  alternative.
- **Rejected.** Durability heads (no slug, branch or liveness; they lag) and an `org.hydrangea.session.mirrors` live view
  (`HydrangeaSDKLiveViewRouting.swift:35-41`), which would re-send what summaries carry.

### 3.5 Wire: protocol-abi stays byte-identical
- **New:** the raw role value `"mirror"`, a CBOR text string that only travels follower → owner, so an old follower never asks as
  a mirror; an older owner treats it as `.follower` and answers `notDesignated` (`LaneMessages.swift:60-74`;
  `HydrangeaNodeLanes.swift:634-653`). And the host bit `canServeLaneMirrors`, encoded only when true
  (`WireMessages.swift:387-391`, `:648-653`). **Unchanged:** `LaneSubject`, `LaneFrame`, the `LaneFollowRequest` shape,
  `overloaded` (a known end reason, `LaneMessages.swift:258-262`), every `ClientMsg`/`HostMsg` kind. protocol-abi stays at 541/541
  (540 pinned vectors plus the README; ABI README `:45-48`), and its `laneFollow` vector keeps `role: "standby"`; the new values
  get round-trip vectors in `LaneMessagesTests` and the capability tests. Hollow native ops are sealed `LaneOp` plaintext, not a
  wire DTO.

### 3.6 Cost model and budgets
- **Owner.** Capture runs per served lane, not per follower: a session with a standby pays no extra capture, and one without
  starts its watcher at its first mirror (3-capture gate). Each mirror adds an outbox (≤ 4 frames, under the ceiling), one seal
  per frame, and a chunk ledger of ~100 B per tree chunk, capped at 65,536 IDs (~6 MiB; ~0.55 MiB here). Steady state is N mirrors
  × the edit rate, KB–MB a minute.
- **Follower.** Disk per session is its tracked plus untracked-unignored bytes (about 90 MiB here; 30 sessions about 2.6 GiB per
  Mac), plus the shared chunk cache, ≤ 1 GiB. Ignored build output never travels.
- **No git on an idle tick.** Every 1 s `followTick` runs `attachWorktreeIfDue` per followed lane, which for an attached lane
  spawns `git rev-parse HEAD` (`HydrangeaNodeLanes.swift:2591`, `:3041-3042`; `LaneWorktree.swift:47-55`): 32 mirrors would be 32
  spawns a second, forever. HEAD moves only when `state.base` changes, so the last moved base is cached per lane and an idle tick
  runs no git (W1).
- **Seeded first reset (W2).** When the session branch or a nearby commit is local (phase 1 follows writers' refs, KG obs 3400),
  the mirror first runs `git worktree add --detach` on it and seeds the replica from that tree as its own, not as local edits. The
  first reset then moves only the listing and the uncommitted delta. The staged standby shares this path. Seeding saves a
  project's first transfer and the cache writes.

| First mirror of a project on a Mac | Rate | Unseeded (~92 MiB) | Seeded (~2 MiB) |
|---|---|---|---|
| vmnet (drills only, no longer published, KG obs 5041) or 1 GbE | ~1 GB/s or ~110 MB/s nominal | < 0.1–1 s | < 0.1 s |
| Wi-Fi or AWDL | ~2.5 MB/s measured (KG obs 5084) | ~39 s | ~1 s |
| Tailnet over WAN | 1–10 MB/s nominal | 10–100 s | 0.2–2 s |
| Relay | never: lanes refuse it (`HydrangeaNodeLanes.swift:523`; B5 `:434`) | | |

- **Chunk cache.** Only a project's first mirror on a Mac moves ~92 MiB: a reset fetches only chunks the cache lacks. Each later
  session of that project moves the listing plus its own edits (~2 MiB) while the 1 GiB cache holds the project. A cold start of
  30 sessions over AWDL is ~150 MiB (~1 min) unseeded, ~60 MiB (~25 s) seeded.
  The 1027 soak measured the real cost of 25 cold session lanes at ~0.75-1.2 GB per reconnect, because chunk dedupe is per
  follower per lane (each lane names the same chunks before any arrive) and bulk Data rode as integer arrays (1.9x; fixed in
  `46bbf8fb5`). The ~150 MiB figure holds only after W2's cross-lane dedupe and seeded first reset, which are therefore
  prerequisites for default-on.
- **Caps** (proposed defaults; node configuration, omitted while default, like `HydrangeaStandbyElection.swift:8-50`). Follower: ≤
  32 mirror lanes, most recently updated first; none new below max(10 GiB, 5 %) free on the volume holding the worktree base
  (`HostDiskProbe` checks the data volume against max(2 GiB, 1 %), `HostDiskProbe.swift:3-22`); under strain (Low Power Mode,
  serious heat, critically low disk) mirrors pause and keep their trees. Owner: ≤ 4 mirror followers per session, 64 in all, ≤ 2
  mirror first resets in flight, standby resets first. Past a cap: `overloaded`; the follower backs off 60 s, doubling to 10 min.
- **The jetsam lesson** (memory brief F, 2026-10-26; INCIDENT `:84-86`, WS4 `:125`; KG obs 4869-4877): no new queue. Every mirror
  byte is reserved before production, ≤ 4 frames wait per follower, a refused mirror parks and replays from the ring, and all
  three fan-out amplifiers are designed out (§3.3: the shared tail restart, the poll deferral, native bytes in the ring). An owner
  relaunch's reset burst is paced by lazy admitted parts (KG `LanePublisher` obs 4866), the first-reset limit and seeding.
- **Watchers and footprint (W1).** Root watch subscriptions exclude the worktree base when it lies under the root
  (`excludedPrefixes`, `HydrangeaTreeWatchBackend.swift:6-8`), so mirror writes never wake a root capture or overflow the registry
  into a whole-root rescan (B6 staged standbys share the exposure). The footprint line gains `mirrorLanes=`, `mirrorFollowers=`
  and `mirrorParked=`, printed only when non-zero (the `stalledPeers` pattern, `HydrangeaNode+QueueDiagnostics.swift:217-250`).

### 3.7 Reconnect and catch-up
- **Short gap** (in the 30 s grace, cursor in the ring): resume by cursor (`HydrangeaNodeLanes.swift:155-157`;
  `LanePublisher.swift:289-321`). **Long gap, owner relaunch, or a cursor out of the ring:** a reset (§2); frames are never
  replayed (the brief's "rolling checkpoint (B5 L1)" is not this path). After atlas's 6+ hour outage on 2026-10-28 (KG obs 4982),
  octopus's mirrors would have held their last state, then taken one paced reset each.
- **Back-off.** Unchanged: stall re-attaches at 15/30/60/120 s, and at least 1 s between reset re-attaches
  (`HydrangeaNodeLanes.swift:147-161`). New: 10 min after `sessionGone` or `notDesignated` unless the summary's `updatedAt` or
  status changes, and 60 s doubling to 10 min after `overloaded`.
- **Degraded-listing guard** (KG `LaneDegradedObservationDeletes`). Inherited: nothing is seeded or captured from a degraded
  listing (obs 4820-4823), and resets are verified against their tree ID (`LaneReplica.swift:270`, `:515-522`). New (W2), because
  N copies multiply obs 4824's hole. *Owner:* never seed or serve a reset from an empty listing while the tree's HEAD lists files,
  which closes obs 4824 at its source. (A "same `manifestID` 5 min later" hold would release on exactly that failure, since an
  empty listing has a fixed ID, while a real mass delete changes it every capture and never releases.) *Mirror:* a reset that
  omits more than half of at least 50 paths keeps a verified pre-image of every path it removes, modified or not (or sets the tree
  aside whole), and applies at once, logging `lanes: mirror reset of session <id> removes <k> of <m> paths; kept <n> pre-images`.
- **Drift sweep (W2).** Fences check bookkeeping, not the disk. So every 10 min, on re-attach and before a role switch or removal,
  a mirror compares only the paths in its replica's entries against a per-path (size, mtime, ctime) recorded at apply (entries
  hold none, `LaneOp.swift:142-152`; without it each sweep hashes ~90 MiB per mirror), and leaves local additions alone: a re-seed
  from a listing would take in `.DS_Store` and editor metadata, and the next reset would back them up and delete them every 10
  min. On a difference it calls `reseed` (§3.1) with those paths, and the next reset backs up and rewrites exactly them.

### 3.8 Policy
- **Destructive with backups.** Mirrors open `.destructive` (the session default, `LaneFollowerPolicy.swift:29-33`) with
  `backupRoot`. The `followerPolicy` closure is keyed by subject only (`HydrangeaNodeLanes.swift:81-87`), so forcing
  `.nonDestructive` for mirrors later needs the role passed in, or it would hit standbys too. No undo journal: a mirror is never
  promoted, and reopening it as standby turns one on.
- **Backup rule.** A local version unlike what the lane last wrote is backed up and verified before any overwrite, delete or
  rename, and a failed backup blocks. Whether an *unmodified* copy keeps a pre-image (INCIDENT `:475-477`, an open owner decision;
  S plan §4.4 reasons the same way) is decision 12. This plan proposes, for mirrors only, none: the owner has it, and N pre-images
  per edit multiply disk churn.
- **The root-lane pause is unchanged** (owner decisions 2026-10-25 and 2026-10-28): B9 never writes a root checkout.

### 3.9 Flags, opt-out and surfaces
- **Kill switch.** `nucleic.convergence.sessionMirrors`, read with `convergenceFlag` like `rootLanes`
  (`AppStore+ProjectConvergence.swift:92-100`) through a new delegate method `followsSessionMirrors()`, default false like
  `followsRootLanes()` (`HydrangeaConvergenceHostDelegate.swift:212`, `:232`), so hydrangead and the iPhone host never mirror.
  Off: nothing followed or served (`canServeLaneMirrors` false); existing trees are set down and go as their sessions leave the
  ledger. S2's registry test (S `:270`) needs the key classified `local`.
- **Default: ON only after the two-Mac mirror drill passes** (decision 3, decided 2026-11-10: the owner runs the drill on Canary 1040 and the default flips in the following build; the earlier proposal, ON from the first canary carrying W1 and W2, is superseded), against precedent: the 2026-10-28 containment switches
  stayed off one more canary (`PLAN:2008-2010`), and S keeps `repoConfig` off because it "writes into real repos" (S `:400`). Here
  the owner asked for this; mirrors write only trees the node created, never a root checkout or repo config; local edits are
  backed up first and a failed backup blocks; every byte is admitted under a ceiling below the standby's; OFF gathers no evidence.
  W0 and W1 alone ship OFF.
- **Per-project opt-out:** the resuscitation opt-out (`AppStore.swift:27893-27896`) already means "no live copy elsewhere" (no
  standby, `AppStore+ProjectConvergence.swift:124-136`; no stamp, so never a candidate); `mirrorEligible` checks it on the owner,
  and only the owner's opt-out applies (S decision 8, `:483`).
- **Node log** (`lanes:` prefix, as at `HydrangeaNodeLanes.swift:3218-3219`): `mirroring session <id> from <owner> at <path>`; `…
  final path <path> is taken; mirroring it under .lanes/`; `mirror of session <id> backed up local <paths> before overwrite`; `not
  mirroring session <id>: <cap|disk|strain|owner does not serve mirrors|relay only|no lane key>`; role switches; made way for /
  adopted by a transfer. W0's lines are in §4.
- **Diagnostics ring.** A new `lanes` category for lifecycle events only. `Category` is a closed Codable enum
  (`hydrangea/Sources/HydrangeaContinuity/MeshDiagnostics.swift:40-68`); the ring lives in memory (nothing in `Sources/` decodes
  it), so no migration. **Network activity.** `HydrangeaNetworkFlowKind.worktreeMirror`, beside `.transcriptMirror`
  (`HydrangeaNetworkActivity.swift:6-28`): one flow per (owner, mirror Mac), resets as events.
- **Mesh Viewer**, beside the pending-reconcile row (`HydrangeaLeasesSection.swift:13-26`): `Mirrors: n/m` (n mirrored live here,
  past the first reset, of m that should be), the waiting reasons (cap, disk, strain, owner offline, owner does not serve, relay
  only, no lane key, path taken), and backed-up local edits (count, bytes). On the owner: `Serving mirrors: f followers on s
  sessions, p parked`.

## 4. Waves

| Wave | Size | Days | Scope |
|---|---|---|---|
| W0 Standby and mirror miss visibility (portable, no switch) | S | 1 | Node log, once per change: `standby: session <id> has no standby: <peer>=<misses>`; `lanes: cannot follow session <id>: no lane key (generation <n>) \| no local project`, from `open()`; on the owner `session <id> not served: <no controller \| terminal \| transferring>`. Mesh Viewer "Standby: none (why)" row. Run on both Macs before W1 to diagnose the trigger (pin-fallback staging under `.lanes/`, octopus set aside after the 120 s coverage grace, a missing key, a clean chat with no controller) |
| W1 Core (portable; switch default OFF) — LANDED 2026-11-03 (`9a26a29fc`) | M | 7 | `.mirror` in `known`, `canServeLaneMirrors` with node overlay, round-trip vectors (0.5). Owner: `resolve` branch, `mirrorEligible`, worktree dedupe, publisher role filtering (hollow ops before the sealer, per-role reset count, polling only for standby/lease, native restart for a follower that becomes standby), admission ceiling as its own class (2.5). Follower: enumeration with precedence, ledger ranking and dedupe, final-path staging without native placement, `backupRoot`, `ignoresNativeOps`, `LaneReplica.reseed`, lock/unlock on every exit, role switches, in-place retarget and the 10 min moved set-down, `stagedTree` for the resuscitator, no-git idle tick, root-watch exclusion, `laneCoverage`/`promote` exclusions, back-offs (3). Fake-mesh tests, ~30 on a `--no-parallel` actor (1) |
| W2 Cost and safety (portable) — PARTLY LANDED 2026-11-04 (`47fedd206`; see "W2 as built" below the table) | M | 5.5 | Seeded first reset (1.5). Caps, disk and strain pause on the base's volume, first-reset limit, footprint fields (1). Drift sweep with the stat record and the mirror mass-omission rule (1.25). Owner-side empty-listing guard (0.25). `LaneFileSystem` seam on `HydrangeaNodeLanesEnvironment` (missing today, INCIDENT `:473-474`) and the fault-injection suite, six scenarios (1.5) |
| W3 App and surfaces — LARGELY LANDED 2026-11-05 (`5618f38a5`), switch default off; see "W3 as built" below the table | S | 4 | Delegate: `followsSessionMirrors`, staging role, switch, opt-out, `mirrorWorktree`, `stagedTreeOwner` for the archived-worktree sweep, artifact sweeper and transfer discard, row `worktreePath` clearing, no-cwd-in-a-mirror guard, sidebar "Mirrored here" and Reveal (2). Mesh Viewer, Network activity, diagnostics category, backups in the parked-edit panel, backup pruning (1.5). Settled mirroring (0.5) |
| W4 Adoption and acceptance | S | 3.5 | In-place transfer adoption (1). Tombstoned same-session adoption (0.5). Darwin `make test`, the two-Mac drill script, and an optional election tie-break preferring a peer that already mirrors the session, which can switch without a reset (2) |
| **Total** | | **21** | |

**W2 as built (2026-11-04, `47fedd206`).** Landed:

- Seeded first reset: a standby or mirror attach declares its local tree ID (never while a path is held by digest only without matching bytes on disk), its base commit, and that it resolves chunk references. An owner whose tree ID matches sends a listing-only reset (`seed: tree`) that bypasses the first-reset slot queue and, for a standby whose cursor is current past the last native op, leaves the native tail alone. A lane that has never completed a reset fills unchanged blobs from its own git object store (ls-tree against the base, cat-file in 32 MiB batches, every blob verified against the listed digest, single blobs over 64 MiB left to the owner, temp files swept on open, no lazy fetch) and asks the owner only for the rest.
- Cross-lane chunk references: a per-node ledger records which lane carries each chunk to each follower device; a second lane sends a reference (`refs`, `acked` in the sealed batch header, only when non-empty and only to followers that asked) instead of bytes. A mirror's queued claim yields to a standby or lease lane, references carry per-chunk deadlines, an acked-but-evicted chunk is asked for at once, and lease lanes take no references and never drain outside a frame. A stale ask after a native-ops frame that forced bytes for just-referenced chunks was found and fixed.
- Disk and strain pause: no new mirror opens, and no cursor-less mirror attaches, while the mirror tree's volume is under max(10 GiB, 5%) less 128 MiB per mirror started this pass (probe cached 30 s), or while the host shows an election strain.
- Byte table (30-lane cold start, 10 standbys and 20 mirrors over distinct overlapping trees): wire 54,139 KiB to 17,937 KiB, exactly the unique bytes; a reconnect after an owner relaunch sends 30 listing-only resets. protocol-abi 541/541 unchanged; `hydrangea/fixtures/lane-seeded-reset/v1` pins the new fields.

The default-on prerequisites for mirrors (seeded first reset, cross-lane chunk dedupe, disk and strain pause) are met.

Remaining in W2: the drift sweep with the stat record, the mirror mass-omission rule, the owner-side empty-listing guard, the `LaneFileSystem` seam with the six-scenario fault-injection suite, and the footprint fields.

**W3 as built (2026-11-05, `5618f38a5`).** Switch default off.

- Switch: `nucleic.convergence.sessionMirrors`, default off for its first canary, read per follow pass and per Welcome; on enables following and the host bit, off ends mirrors. Enable with `defaults write xyz.blakeslee.nucleic.desktop.canary nucleic.convergence.sessionMirrors -bool true` or the Settings toggle (Hydrangea, "Mirror other Macs' live session worktrees"); followers start on their next connection.
- Placement and locks: a mirror opens at the group's final path when it is free, else under `.lanes/<id>`, as a registered detached worktree locked with a reason. `LaneWorktree` gains lock, unlock, lockReason, isLocked and a lock-aware remove (unlocks first, by path when the directory is gone, drops other admin entries naming the path, deletes only a direct child of the worktrees registry) and holds a lock across move. A mirror becoming an unelected standby or a lease moves its tree into `.lanes` and unlocks it.
- Removal rules: every removal goes through one path. A tree that is not a lane is left alone; an unknown answer from git keeps it and retries with back-off; a tree with drift from the lane's entries is moved aside under `.lanes/.set-aside` (pruned at 14 days or 1 GiB), not deleted; a tree a process works in is kept; a path a transfer, resuscitation or elected standby needs is yielded.
- Settled mirroring: a mirror whose sessions all finished is set down, not deleted; it counts against the 32-lane bound, is collected after 7 idle days and first when disk is low.
- Sweepers: `stagedTreeOwner` answers for staged standby and mirror trees from the live service or, before it starts, from the on-disk records and the lock reason. The archived-worktree sweep (which also skips moved tombstones until the lanes have run once), the artifact sweeper and the transfer and resuscitation discards skip those paths; `createSession` refuses an inherited mirror worktree; the root watch excludes the whole worktree base.
- Mesh Viewer: a Mirrors section fed by `laneMirrorReport`.
- Bugs found on the way: URL equality on directories (trailing slash) in the lane rekey, and the worktree retry stamped after git returned instead of when the try began.
- Remaining in W3: the sidebar "Mirrored here" row and Reveal, tombstone `worktreePath` clearing, the Network activity flow kind, the owner serving settled sessions once. Also noted by the W3 review, outside its region: the `removeStagedTree` registry check and the `rekeyFollowed` pre-move drift check. W4 is unchanged.

**W1 as built (`9a26a29fc`, node side, dark: `followsSessionMirrors()` defaults false and `canServeLaneMirrors` is advertised only when on).**

- Per-group mirrors: one mirror per worktree group, enumerated from the resuscitation ledger for held projects of every direct peer, skipping groups the Mac stands by for, leases or promotes, trunk paths and its own sessions. The owner serves `mirror` to paired direct Macs that hold the project and key and are neither owner nor standby, and not to sharers or laneless sessions.
- Placement: trees live under `.lanes/<lane owner id>` as registered detached worktrees, excluded from the root watch; final-path placement with locks is not in W1.
- Drop-and-reopen switches: a mirror-to-standby switch drops the cursor and reopens so the native tail restarts; there is no in-place role switch.
- Refusal holds: a refusal holds a mirror and re-keys it to the next member instead of deleting it. Caps of 32 per Mac (with hysteresis), 4 per group and 64 per owner answer `overloaded` with a 60 s to 10 min hold; admission ceiling 32 MiB per peer and 128 MiB per process.
- Mirror records: `mirrors/<id>` records let a relaunch resume wanted mirrors and collect unwanted ones.
- Also: native appends are hollowed per follower at send time (opSeq kept; an empty native append on any other replica is drift); native polling runs only while a standby or lease follower is attached; idle attached lanes retry a missing base with a 5 s to 60 s back-off. No wire change; protocol-abi 541/541.
- Moved to W2: seeded first reset and cross-lane chunk dedupe (prerequisites for default-on), disk and strain pause, drift sweep. Moved to W3: the app switch, final-path placement with locks, sweeper awareness, settled mirroring, Mesh Viewer. Moved to W4: in-place role switches.

Size labels are the nearest tracker bucket (S=2, M=5, L=10, KG obs 5047); the days are the estimate, allowing for the five review
rounds recent waves took (KG obs 5030, 5083) and six test suites per safety change (INCIDENT `:266-308`).

**Dependencies.** B6 slice 2 is built (`PLAN:526`): its staging, set-down and yield are generalized, not rewritten. C5 is built
through P9: precedence is reused, leases are unchanged, `retargetLeaseFollow` is the pattern for a switch but not for its re-seed
(§3.1). Lane safety has landed (D4/D5, D6, D15; INCIDENT `:266-308`; KG obs 4820-4823); W2 closes obs 4824, and the root-lane
pause is not a dependency. Memory brief F is built. Track D: none.

**Owner-side steps.**
1. Take the §6 defaults, or choose. Install the Metal toolchain on octopus; Darwin `make test` is blocked without it (KG obs 5046).
2. Build a W0 canary, install it on **both** atlas and octopus, and read the log lines to find why the ivy session was not there.
   Then build one canary with W1–W3 and install it on both. An older owner advertises no `canServeLaneMirrors`, so its sessions
   are not mirrored. Each Mac needs (checkout size × live sessions) + 10 GiB.
3. Run the drill (about 30 min). On octopus, `~/.nucleic/control/ivy/.nucleic/worktrees/humble-velvet-bison-cknl` follows atlas's
   edits within about 2 s on LAN, `git status` there matches atlas, and `git -C ~/.nucleic/control/ivy worktree list` shows it
   locked. An edit there is backed up, then overwritten at atlas's next edit of that file. Ten minutes off the network end in one
   reset. Moving the chat to octopus works (in place after W4), and archiving it on atlas removes the mirror.
4. Send a day of footprint lines and `Mirrors: n/m` readouts from both Macs to tune the caps.

## 5. Tests

**Unit** (Linux, on the fake mesh `hydrangea/Tests/HydrangeaNodeTests/Convergence/HydrangeaLaneTestMesh.swift`, extending
`HydrangeaNodeLanesStagingTests.swift`; `--no-parallel` per B5 `:1352`):
- **Visibility (W0).** No standby logs its misses once per change; a missing key logs from `open()`; an unserved session logs why
  on the owner.
- **Serving.** A paired direct Mac with the project and key is served. `notDesignated` goes to: below control scope, `.iphone` or
  `.cloud`, missing project or key, opted out, switch off, a root or nvrsion-trunk session, a dedupe loser. The relay is dropped,
  each cap answers `overloaded`, an unknown role is still served as `.follower`.
- **Publisher.** A mirror gets no transcript, trace tail or checkpoints; its native ops are hollow with contiguous opSeqs,
  admitted at the hollow size, and a no-op on the replica. A mirror-only lane never polls the native file, a mirror reset leaves
  the standby's tail alone, and the ceiling refuses mirror frames, with no budget wait, while standby frames pass.
- **Enumeration.** Every candidate of every held project becomes a mirror; a designated one becomes standby and a lease wins. Own
  sessions, unheld projects, a missing key, opt-out and switch-off are excluded; dedupe holds; caps order by unsettled then
  recency; disk or strain pauses new mirrors.
- **Placement and switches.** The record precedes the tree; a taken path falls back to `.lanes/` with a log line; the lock is set
  and cleared before every removal. Mirror ↔ standby keeps the tree and cursor with no tree reset, and the promoted native file is
  byte-identical to the owner's; standby → mirror deletes the native copy; mirror → lease reopens with the lease's options. After
  a switch or a sweep, an edited or parked path ends up as a verified backup plus the owner's version (`reseed`).
- **Local edits and lifecycle.** An edit followed by an owner op leaves a verified backup plus the owner's version; a read-only
  backup root blocks the apply and holds the cursor. The sweep catches an edit to an untouched path via the stat record and
  ignores a local `.DS_Store`. Archive sets down and removes, or moves the tree aside when it differs. A move between two other
  Macs keeps the mirror 10 min and retargets it, else removes it. A transfer yields (W1) or adopts when clean (W4); a
  resuscitation onto a mirroring Mac yields the tree, even locked; the archived-worktree sweep and artifact sweeper skip it. After
  a failover the old owner becomes a mirror (W4). An idle tick spawns no git.

**Wire and gates.** Round-trip vectors for `laneFollow {role: "mirror"}` and `canServeLaneMirrors`; no new corpus. Purity (SDK
design §10.9) and `make check-convergence` (`Makefile:61-64`) stay at convergence 549/0, purity 180/8, protocol-ABI 541/541
(`PLAN:1221`).

**Fault injection** (W2, through the node `LaneFileSystem` seam): the owner vanishes between reset parts (nothing is deleted
before completion, `LaneReplica.swift:703`) or mid-frame (the mirror resumes by cursor); ENOSPC on a write or backup (the apply
blocks, no partial file, the disk guard pauses new mirrors); EACCES or a dataless file (the backup fails, the apply blocks); a
slug race (never adopted); a clean but empty listing from a fresh publisher (the owner serves no reset, a mirror reset keeps a
pre-image of each removed path); an owner relaunch with 3 mirrors × 20 sessions on a small budget (standby frames never refused,
peak under the ceiling, the `HydrangeaMeshBudgetSoakTests` pattern).

**Linux vs Darwin.** Linux runs all of W0–W2 in a scratch container. Darwin runs the AppStore delegate tests (staging path,
switch, opt-out, `followsSessionMirrors`, sweeper skips), Mesh Viewer and Network activity tests, FSEvents root-watch exclusion,
`git worktree lock` under Apple's git, `make test` and the two-Mac drill.

## 6. Open decisions for the owner (each with a default)

Owner, 2026-11-10: defaults ACCEPTED as written for 1, 2, 4, 5, 6, 7, 8, 9, 11 and 12; decision 3 is decided with a changed rule (below); 10 was resolved 2026-11-01. Each item is marked.

1. **Local edits in a mirror.** Default: the host wins, with a backup. Alternative: B6's adopt-and-park, where the local version
   wins and the mirror silently diverges until resolved. Decided 2026-11-10 (default).
2. **Start rule.** Default: immediately, every live session within the caps, most recently updated first (the literal decision).
   Alternatives: only the last 7 days, or only sessions with `diffStat.filesChanged > 0`. Decided 2026-11-10 (default).
3. **Kill-switch default.** Default: ON from the W1+W2 canary (§3.9 explains the departure from precedent). Alternative: OFF until
   a soak. Decided 2026-11-10, not the default: ON only AFTER the two-Mac mirror drill passes. The owner runs the drill on 1040, and the default flips to on in the following build if it passes; until then the switch stays off. Supersedes "ON from the W1+W2 canary".
4. **Opt-out.** Default: reuse the resuscitation opt-out. Alternative: a separate "keep chats on this Mac" opt-out, for which the
   follower reads `PeerPresence.sessions`; still no live view. Decided 2026-11-10 (default).
5. **Read-only marker.** Default: the lock reason, the staging record and the app guard. Alternative: also clear write bits,
   though every apply and adoption must restore them. Decided 2026-11-10 (default).
6. **Settled sessions** (finished, interrupted or errored, unarchived). Default: mirror once per change, then detach (W3).
   Alternative: non-terminal sessions only. Decided 2026-11-10 (default).
7. **Adoption.** Default: W4 adopts transfers and tombstoned same-session trees in place when clean. Alternative: always yield and
   check out again. Decided 2026-11-10 (default).
8. **Mirror backups.** Default: pruned after 14 days or past 1 GiB per Mac, oldest first; the Mesh Viewer counts them, with
   Restore and Discard. Alternative: never auto-deleted. Decided 2026-11-10 (default).
9. **Manual promotion of a mirror.** Default: never. Alternative: a manual Resuscitate may adopt one when no standby is reachable. Decided 2026-11-10 (default).
10. **Naming.** Resolved 2026-11-01: the drills row is B10. The tracker's former B9 ("Drills for B2–B8") was renumbered "B10 Drills for B2–B9", so this file's name holds.
    Code: role raw value `mirror`, node types `…WorktreeMirror…`. "Mirror" already means the
    transcript mirror (`HydrangeaNodeLanes.swift:9`, `:46`) and S's write-into-home opt-in (S `:180`); users see "mirror", and
    code avoids `HydrangeaSessionMirror`.
11. **Sandbox exposure.** Default: mirrors stay in the worktree base the sandboxes mount; writes are overwritten with a backup
    (§3.2). Alternatives: mirrors outside the mounted base (breaks the real-path decision), or narrow each mount to the session's
    own worktree. Decided 2026-11-10 (default).
12. **Pre-images of unmodified copies in a mirror** (INCIDENT `:475-477`). Default: none (§3.8). Alternative: keep one, as root lanes do. Decided 2026-11-10 (default).

## 7. Tracker summary (B9)

```
B9 Session worktree mirrors | L | planned 2026-11-01, ~21 eng-days (HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md).
Owner decision 2026-11-01: every Mac holding a project keeps a live copy of every live session worktree at <project>/.nucleic/worktrees/<slug>.
How: a `mirror` follow role on B5 session lanes; owners serve it to paired direct Macs holding the project and key; followers enumerate from the resuscitation ledger.
Roles: the owner writes; the B6 standby stays the one promotable copy; mirrors are never promoted or counted as coverage.
A mirror is a locked, detached, registered worktree at the final path; tree ops only (no transcript, native file or checkpoints); local edits backed up, then overwritten.
Wire: raw role value `mirror` plus the additive `canServeLaneMirrors` bit; no new kind or live view; protocol-abi 541/541 byte-identical.
Budgets (proposed): <=32 mirror lanes per Mac, <=4 per session and <=64 per owner, a 32/128 MiB admission ceiling under the standby's, seeded first resets, drift sweep, mass-omission rule.
Flags: nucleic.convergence.sessionMirrors (ON only after the two-Mac mirror drill passes, in the build after Canary 1040; supersedes ON from the W1+W2 canary); resuscitation opt-out reused; root-lane destructive pause unchanged.
Waves: W0 miss visibility 1 d, W1 core 7 d, W2 cost and safety 5.5 d, W3 app and surfaces 4 d, W4 adoption and Darwin acceptance 3.5 d.
Open: 12 owner decisions with defaults. The tracker's former B9 ("Drills for B2–B8") row was renumbered B10 on 2026-11-01.
```
