# Hydrangea B6: Warm standby

Status: **first slice landed, uncommitted, 2026-10-15.** It covers the per-session election, the
second-path confirmation, the `.lane` code source and the warm-standby drill. Still open: §6.

This is the plan and as-built record for item B6 of
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md):

> A standby is chosen per session by the scorer: an always-on or AC host that holds the project,
> preferring a different failure domain and lower RTT. It holds the worktree lane, transcript,
> latest checkpoint and a prepared workspace image, and keeps a pre-spawned backend process where
> the adapter allows it. Promotion: compare-and-set claim of generation+1, then `resume(at:)`.

B6 starts from what B5 supplies ([HYDRANGEA_CONVERGENCE_B5_PLAN.md](HYDRANGEA_CONVERGENCE_B5_PLAN.md)
§7, "What B6 picks up"):
- the live lane;
- the transcript and native file on the stream;
- standby coverage in presence;
- `HydrangeaStandbyEvidence`;
- the promotion hook `promoteSessionLane` / `finishSessionLanePromotion`.

## Owner decisions that bind B6

- **Warm standby for every live session** whenever an always-on or AC peer can hold the project.
  A project can opt out; the existing per-project resuscitation opt-out is that switch.
- **Detection** takes about 2–5 s in general, and is sub-second only on qualifying paths.
  **Promotion** takes milliseconds once detection is done.
- **After a takeover** the standby re-runs the interrupted step, unless the trace shows network
  reach or a write outside the worktree; then it asks the owner. That is B7, not this slice.
- **Automatic failover stays opt-in** (`Configuration.resuscitationPolicy.automaticProjectIDs`).
  B6 leaves it there.
- **A 2 s cut on a sub-second path is a failover** (2026-10-14). B6 adds a second-path (or relay)
  confirmation before promotion.
- **Second-path design** (owner, through the supervisor, 2026-10-15): option A, the relay
  confirms, with the debounce as fallback, below. The drill runner's `crash` keeps its power-loss
  meaning, so the relay socket lingers. A distinct `processCrash` fault, whose socket closes at
  once, is a follow-up (§6).
- **The confirmation window and the relay cadence are configuration**, and both read the node
  clock.

## 1. The `.lane` code source

`HydrangeaSessionResuscitator` (`hydrangea/Sources/HydrangeaNode/Resuscitation/`) tries the lane
before the shards.

- **The source.** `HydrangeaResuscitationEnvironment.restoreFromLane` (optional) takes a
  `HydrangeaLaneRestoreRequest`:
  - project root, session, worktree path and branch;
  - the dead owner's generation (a lane following another generation is not used);
  - `rollBackToCheckpoint`;
  - `nativePlacement`.

  It returns a `HydrangeaLaneRestore`: the restored worktree, the placed native file (or nil)
  and the step it rolled back to. A nil answer falls through to `restoreWorktree` (the shards),
  then the pushed branch, as before.
- **Native placement.** For Claude, before calling the lane, the resuscitator asks the transfer
  destination where the native file goes (`nativeDestination`, the same decision the shard
  restore uses). The lane's adoption places its copy there, cut and verified. When it did,
  the staged manifest names that file, verified, and the shard native restore is skipped. Codex
  rollouts are not located yet (B5 wave 4), so a Codex lane carries no native placement.
- **Rollback.** `rollBackToCheckpoint` is false for Claude until the F4 follow-up spike (B5 §8)
  shows `--resume` continuing from a tool-result cut. Claude therefore keeps its lane tip, the
  turn boundary. Codex rolls back to its last accepted v1 checkpoint.
- **Commit or put back.**
  - `finishLanePromotion(id, committed: true)` runs right after activation commits.
  - Any failure before activation puts the lane back (`committed: false`) before the
    uncommitted files are discarded, so the discard finds nothing of the lane.
  - When automatic activation fails, the ownership row decides. If it now names this host, the
    lane is committed; otherwise it is put back. If the row cannot be read, the lane is left
    alone, and the lane service settles it on its next pass (B5 wave 3).
- **Record.** `codeSource(of:)` answers `.lane`, `.shards` or `.remote` for the last attempt.
- **App.** `AppStore.makeHydrangeaResuscitator` wires `restoreFromLane` to
  `restoreResuscitatedLane` (`AppStore+ProjectConvergence.swift`), which calls
  `node.promoteSessionLaneRestore` and logs the source, the step and where the native file came
  from. It wires `finishLanePromotion` to `node.finishSessionLanePromotion`.
  `restoreResuscitatedWorktree` is now the shard half only.

## 2. Per-session standby election

### 2.1 The scorer: `HydrangeaStandbyElection` (pure, `HydrangeaNode/Resuscitation/`)

**Hard filters.** A peer qualifies only if it:
- is not the owner;
- has a live direct path now (a connection that is not the relay; lanes never ride the relay);
- can own sessions and run agents, and is not departing;
- is on steady power (`alwaysOn` or `powerSource == .ac`; an unknown reading does not count);
- shows no known strain;
- holds the project (its descriptor matches the owner's own);
- advertises the lane key's namespace in `decryptableProjectKeyGenerations`.

**Order:**
1. the pinned "Standby Mac", when it qualifies;
2. the incumbent: the owner's last choice, or a peer already covering this session at this
   generation;
3. outside the owner's failure domain;
4. a lower median heartbeat RTT; an unmeasured peer comes after every measured one;
5. always on, before AC alone;
6. lower `MeshDispatchScorer.effectiveLoad`;
7. device ID.

The incumbent ranks above everything except the pin, because a change costs the new standby a
full lane reset.

### 2.2 The elector and the node

- **`HydrangeaStandbyElector`** (`HydrangeaNode/Convergence/HydrangeaStandbyAssignments.swift`)
  keeps the incumbent per session. A standby that has published no coverage of the session
  within `coverageGraceSeconds` (120 s) is set aside for `setAsideSeconds` (600 s), and the next
  peer is tried. This catches a pre-B5 peer, or one that cannot open the lane. Coverage restarts
  the grace.
- **When it runs.** `HydrangeaNodeConvergence.refreshStandby` runs the election on every 2 s
  pass, over `delegate.standbySessions()`. The app answers those with its live chats, minus
  projects that opt out of resuscitation.
- **Inputs.** `HydrangeaNode.standbyElectionInputs`:
  - this host's card (projects, failure domain);
  - every other host's card;
  - direct-path state from the peer snapshot (connected, transport not `.relay`);
  - RTT from the monitor's path qualifier (`HydrangeaPathQualifier.medianRTTMilliseconds`).
- **Answers** go into `HydrangeaStandbyAssignments`, a lock box the node holds as
  `nonisolated let standbyAssignments`. `node.electedStandby(for:)` reads it synchronously:
  - the elected standby, or nil when no peer qualifies, for a session the election ran for;
  - the pin, for any other session (B5's behaviour, and a host that elects nothing).
- **Republishing.** Sessions whose answer moved go to `delegate.standbyAssignmentsChanged`. The
  app republishes their rows (`broadcastSessionFacetChange`), and that republish is how the new
  standby learns its name.
- **Configuration.** `Configuration.standbyElection` (`HydrangeaStandbyElectionPolicy`: `enabled`
  default true, the grace, the set-aside) is encoded only when not default.
  `node.setStandbyElectionPolicy` replaces it. `Configuration.standbyDeviceID` remains the pin.

### 2.3 Where the answer goes

- **The owner** stamps it on `SessionSummary.standbyDeviceID` (`AppStore.publishedStandbyDeviceID`)
  and on `HydrangeaSessionWorktree.standbyDeviceID`, which authorizes the lane follow. Neither is
  set when:
  - the answer is nil or names this host;
  - the chat moved away;
  - its project opts out.
- **The standby** follows a peer session's lane, and publishes coverage for it, when
  `HydrangeaStandbyCandidate.standbyDeviceID` (the owner's last summary, through the ledger)
  names it. When the summary names nobody (a pre-B6 owner), the standby follows when its own
  pin names itself, B5's rule (`HydrangeaStandbyCandidate.designates`). This rule replaces B5's
  "this host is the configured standby" gate in the lane follower and the coverage registry.
- **Observers.** `HydrangeaResuscitationObservation.designatedBackup` (optional) lets the monitor
  prefer the session's own standby over the policy's `designatedBackupDeviceID`. The app's
  `automaticFailoverObservations` (A2's file) can pass `HydrangeaStandbyEvidence.Result.designatedBackup`.
  Until then, the covering standby wins anyway as the newest replica.

**No wire change.** `SessionSummary.standbyDeviceID` and `RunnerPresence.standbyCoverage` are
B5's. No presence field was added: the election reads existing cards, the peer snapshot and the
monitor's RTT.

## 3. Second-path confirmation (`HydrangeaResuscitationMonitor`)

The owner turns suspect when a qualified path goes `missTolerance` (3) slots silent, 300 ms at
100 ms. From then:
- **The winner alone acts.** Every other member reports `.electing`.
- **Within `confirmationWindowMilliseconds` (1000)** the winner asks the relay every
  `relayConfirmationIntervalMilliseconds` (250): at most 4 probes, at 0.3, 0.6, 0.9 and 1.2 s
  after the last reply. A `.hostAbsent` answer promotes at once (handoff confirmation
  `.relayAbsent`).
- **No confirmation.** A relay that still sees the owner (alive, or a dead socket lingering until
  its ping timeout) or cannot be asked confirms nothing. The session then waits out the general
  tier's debounce on the silent path, measured from the suspicion: 3 s when a standby covers it,
  45 s otherwise. It promotes if the path is still silent (handoff confirmation `.debounce`).
- **An answer on the path** at any point calls it off.

No other direct path exists to confirm on: `PathHeartbeatHub` keeps one path per device, and
asking a third host would need a wire verb.

Both parameters live in `HydrangeaSubSecondParameters` (`Configuration.subSecondDetection`), and
are encoded only when not default. Every timer reads the injected node clock. The relay probe's
own timeout reads the clock its host builds it with: the drill's virtual clock in the runner, and
the continuous clock (the node's production clock) in the app.

**What it means:**

| Case | Before B6 | B6 |
|---|---|---|
| Process crash (OS closes the relay socket) on a qualified path | 0.3 s | about 0.3–0.6 s (relay confirms) |
| Power loss or kernel panic on a qualified path (relay socket lingers ~30 s) | 0.3 s | 3.3 s (debounce) |
| Wired cut under 3.3 s, owner alive in its relay room | failover at 0.3 s | no failover |
| Wired cut longer than 3.3 s, owner alive | failover | failover at 3.3 s; the fence settles it (decision 7), as the owner decided |
| No qualified path | relay absence + 3 s / 45 s | unchanged |

## 4. Drills

New scenarios:
- **`warm-standby-takeover`**, the B6 end to end.
  - Setup: refuge-1 and refuge-2 are both on AC and both hold the project; refuge-2 sits on a
    0.4 ms wired path. The workload names no standby.
  - Election: the subject elects refuge-2 on RTT. Without the election, refuge-1 would win on
    device ID.
  - Crash at t=5: refuge-2 is promoted at t=8.3, 3.3 s after the crash, through the debounce.
  - Safety holds: one owner, refuge-1 and observer-1 seize nothing, and the subject relaunches at
    t=15 and steps down.
  - Lane half: the lane fake mesh with no "Standby Mac" anywhere. The standby follows because
    the owner's worktree and ledger name it. The real resuscitator takes the `.lane` source,
    rolls back to step 4 and commits. Handoff is 0 ms on the node clock, about 27 ms of wall time
    on 2-core Linux.
- **`wired-cut-needs-confirmation`**: a 2 s wired cut with the subject still in its relay room.
  There is no takeover, and the relay never confirms the subject gone. In the library.

Changed scenarios, regenerated deliberately:
- `sub-second-path-takeover` and `promotion-from-lane-subsecond`: promoted within 4 s (3.3 s
  measured), relaunch moved to t=12, duration 15 s.

Runner changes:
- A session without a workload `standby` gets the owner's elected one. The runner uses the real
  `HydrangeaStandbyElector` over the refuges it is linked to: observers stand for hosts without
  the project, refuges carry the drill project's key, and a direct path its RTT. The coverage
  grace is infinite, since the runner moves no lanes.
- The single-refuge scenarios elect refuge-1 and behave exactly as before.
- B4's eager-detector test now shows the confirmation stopping the LAN blip. A cut held past the
  debounce still fails over at 8.3 s, and the fence settles it.

## 5. Validation (2026-10-15)

- **Linux, scratch container** (`--scratch-path hydrangea/.build/b6`, `-j 2`, `--no-parallel`):
  - build and test build clean;
  - filtered `Convergence|Lane|HydrangeaDrill|Resuscitat|Standby|SyncHost|PeerClient`: 339 of
    339;
  - HydrangeaNodeTests: 672 of 672;
  - HydrangeaMeshTests: 263 of 263;
  - HydrangeaConvergenceTests: 33 of 33.
- **Gates.** No new wire message kinds and no ABI change:
  - both corpora at 156/114 ×4, byte-identical;
  - convergence 549/0;
  - purity 178 hits, 8 unclassified (unchanged).
- **Darwin**, in the macOS VM on a local-disk copy, `swift build --build-tests -j 2`, filtered
  `ProjectConvergence|Convergence|Resuscitat|Standby`: 26 of 26 in two runs, including the three
  new `HydrangeaResuscitationTests`.
  - The first run, straight after the build, failed `ResuscitationOptOutStoreTests` once with
    `notPrepared(sessionAttribution)`.
  - That test passed 5 of 5 afterwards, alone and in the suite. Treat it as a load-sensitive
    flake.

## 6. Still open

- **The prepared workspace image and the pre-spawned backend** (the platform plan's "warm" half
  beyond the lane): not started. They need the backends (A2) and C1's workspace engines.
- **The Standby Mac picker UI** (A2): the setting exists; there is no UI yet.
- **A `processCrash` drill fault** whose relay socket closes at once, so the corpus covers both
  the ~0.3 s and the ~3.3 s outcomes. It needs an additive fault kind in
  `HydrangeaProtocol/Drills` and the codec fixture.
- **`automaticFailoverObservations` passing `designatedBackup`** (A2's `AppStore+Evacuation.swift`).
- **The F4 follow-up spike**, which would let Claude roll back to a tool-result cut.
- **Codex rollout location** in the app (lanes carry no Codex native file yet).
- **B7**: redo or ask after a takeover.
- **Real hardware**: two Macs on a LAN, an elected standby, a pulled cable under 3 s (no
  failover), and a killed owner. Record the handoff and the time to first output.
- **Decision 5's default** (failover opt-in): unchanged; revisit after the hardware run.
