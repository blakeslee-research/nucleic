# Hydrangea B6: Warm standby

Status: **slice 2 built, 2026-10-20, uncommitted (§10): an elected standby stages the lane and its
native file at the session's final path, so the slice-1 policy prewarms for real and promotion
moves nothing.** The pre-spawn contract slice was committed in 92eab9d5e0 (§9). Codex prewarm runs
by default; Claude stays behind `nucleic.resuscitation.claudePrewarm`; automatic failover stays
opt-in. Linux green, Darwin not run. What remains for B6 to be done: §10.9.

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
- **Final-path staging is on by default** (owner, through the supervisor, 2026-10-20) for an
  explicitly elected standby: the owner's summary names this host. The B5 "Standby Mac" fallback
  never stages. `nucleic.resuscitation.stageAtFinalPath` = false turns it off. It changes only
  where the elected standby keeps its lane, plus the native copy; automatic failover stays opt-in
  and Claude prewarm stays behind its own setting.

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

- **Pre-spawned backend:** contract, both adapters and host wiring built 2026-10-18 (§9); the
  final-path staging that ungates production spawning built 2026-10-20 (§10). Real-CLI acceptance
  is still open (§9.4). **Prepared workspace image:** still open, depending on C1's workspace
  engines.
- **The Standby Mac picker UI**: built 2026-10-16, see §8.1. Not run on Darwin.
- **A `processCrash` drill fault** whose relay socket closes at once, so the corpus covers both
  the ~0.3 s and the ~3.3 s outcomes. It needs an additive fault kind in
  `HydrangeaProtocol/Drills` and the codec fixture.
- **`automaticFailoverObservations` passing `designatedBackup`**: done 2026-10-16, see §8.3.
- **The F4 follow-up spike**, which would let Claude roll back to a tool-result cut.
- ~~**Codex rollout location** in the app (lanes carry no Codex native file yet).~~ Built
  2026-10-20 for host runs (§10.5); containerized Codex is still open.
- **B7**: redo or ask after a takeover.
- **Real hardware**: two Macs on a LAN, an elected standby, a pulled cable under 3 s (no
  failover), and a killed owner. Record the handoff and the time to first output.
- **Decision 5's default** (failover opt-in): unchanged; revisit after the hardware run.

## 7. B7: re-run or ask after a takeover (2026-10-16, uncommitted)

Owner decision 2026-10-08: after a takeover the standby re-runs the interrupted step, unless the
trace shows it reached the network or wrote outside the worktree; then it asks the owner.

### 7.1 The decision (`HydrangeaRedoPolicy`, pure, `HydrangeaNode/Resuscitation/`)

- **Input:** the lane's accepted checkpoint (turn index and step k) and, from the trace (C3 N5:
  `node.trace.steps` and `stepSummary`), the step index of that turn and a summary of every step
  after k. A fence that never arrived means a re-run from k repeats every later step too, so all
  of them count.
- **Re-run** only when each step after k reads clean through C3's table
  (`HydrangeaTraceRedoPolicy`): `notObserved` everywhere, or `unknown` for a step whose tools are
  all on the pure list (`Read`, `Grep`, `Glob`, `LS`, `TodoWrite`).
- **Ask**, with reasons in this order:
  - `networkReach`: an observed connect outside loopback/unix/host service, or an in-process
    network tool (`WebFetch`, `WebSearch`), which leaves no kernel evidence;
  - `outsideWorktreeWrite`: an observed write to a shared mount, the host or an unknown scope,
    and a git-dir write while `gitDirWritesAsk` (on by default, C3 open point 5 still open);
  - `credentialRead`: a credential read the summary flags;
  - `traceUnavailable`: no trace here, a read error, a checkpoint without a turn index, no step
    after k in the trace, or `unknown` evidence (a missing facet, a gap, an unsealed tail) for a
    step that can act. Never a silent re-run.
- The decision carries the steps, the tools, the unknown reasons and the evidence event ids.
- `Configuration.redoPolicy` (`enabled`, the two tool lists, `gitDirWritesAsk`) is encoded only
  when not default. Off: no decision, the session waits for the user as before B7.

### 7.2 The promotion path

- `HydrangeaLaneRestore` gained an optional `checkpoint` (the cut's `AgentStepCheckpoint` when the
  lane rolled back), filled by the node's promotion; `restoreResuscitatedLane` passes it through
  and logs it.
- `HydrangeaSessionResuscitator` decides **after** activation, so trace reads never delay the
  claim, and only for a lane rolled back to a backend checkpoint: a shard or remote restore, or a
  Claude lane kept at its tip, has nothing to re-run from. `redoDecision(of:)` records it.
- The host is reached through a new protocol, `HydrangeaResuscitationRedoDelegate`, found on the
  transfer payload delegate (the `effectiveStepHandoff` pattern), so `makeHydrangeaResuscitator`
  is unchanged: `resuscitationRedoEvaluator()` (the app returns `node.redoEvaluator()`: the
  node's trace and `redoPolicy`) and `resuscitatedSessionRedo(_:)`. No wire or DTO change.

### 7.3 The app

- **Re-run:** A5's step resume, the path a step handoff continues on. The checkpoint is localized
  for where the native file now lives (`AppStore.localized`) and handed to
  `SessionController.resumeAfterHandoff`, with a chat note. A checkpoint the backend refuses
  (`StepResumeError`, step boundaries off) leaves the chat waiting for the user, noted.
- **Ask:** `AppStore.pendingResuscitationRedos` (`ResuscitationRedoPrompt`, in
  `ChatAttentionAlerts.swift`), a chat note with the reasons, and the `.blocked` status cue.
  Settings ▸ Remote ▸ **Interrupted steps** (beside "Interrupted arrivals") offers **Re-run** and
  **Resume without re-running** (`answerResuscitationRedo`). Nothing runs until the user answers.
  A chat that moved on since it asked (its transcript grew, or a turn runs) is not re-run from the
  old checkpoint.
- The card in the chat itself is built (§8.2); the phone is still open.

### 7.4 Drills

- **`takeover-redo-clean`** and **`takeover-redo-asks`**: the node runner promotes refuge-1 3.3 s
  after a power-loss crash with safety holding (the lane expectation pending, `liveLanes`). The
  lane half runs the real resuscitator over the lane fake mesh: steps 1–4 as Codex checkpoints,
  step 5 half written, a fake trace source (`DrillRedoTrace`: the real step clock and summarizer,
  holding the owner's tail through the crash). Clean: step 5 wrote only in the worktree, so the
  host re-runs from step 4. Asks: step 5 also connected to an internet address, so the host
  records an ask (`networkReach`, one evidence id) and re-runs nothing. The `promotedFromLane`
  expectation's `outcome` (and `reason`) name the result.
- **`processCrash`** (B6's follow-up): an additive harness fault kind and drill capability. The
  node runner crashes the host and closes its relay socket at once. `process-crash-takeover` is
  `sub-second-path-takeover` with it: the first relay probe finds the room empty and the standby
  promotes about 0.3 s after the crash, against 3.3 s for the power-loss case.

### 7.5 What a real takeover does today

- ~~The standby holds only the owner's **sealed** trace segments: C3's `HydrangeaTraceTail` is not
  streamed on the lane yet. An interrupted step's slice is therefore `unknown(openTail)`, and the
  decision asks (`traceUnavailable`) unless every tool was pure.~~ **Closed 2026-10-16
  (uncommitted; HYDRANGEA_CONVERGENCE_B5_PLAN §11):** the owner streams its open trace tail on the
  lane (`LaneFrame.traceTail`) and the standby's trace joins it to the sealed segments, so the
  redo decision reads the interrupted step at `liveThrough(ownerClock)` by its evidence: clean
  re-runs, a connect asks `networkReach`. `traceUnavailable` now means the tail is genuinely missing
  (the owner traced nothing or streamed nothing, the standby restarted since) or the owner died
  with a backlog it had not sent (`openTail`). The residual window is B5's cadence, 50 ms to 1 s.
  `takeover-redo-clean-tail` drills it: the standby re-runs step 5 with no trace handed to it.
- B5 now publishes rolling step fences (`HydrangeaNodeLanes.fenceCompletedSteps`); the older
  statement that no rolling fences exist is superseded. Step boundaries remain off by default,
  Claude lanes keep their tip until the F4 follow-up, and the app's `nativeTranscript` lane
  source still locates Claude files only. Codex step transfers ship a rollout as an extra
  payload (`AppStore+Transfer.stageCodexRollout`), which does not close the continuous standby
  lane's native-rollout gap. A takeover without a backend checkpoint still waits for the user.
  *2026-10-20:* the gap is closed for host-run Codex (§10.5): the lane streams the rollout
  continuously and every step fence waits for its bytes. Containerized Codex is not covered.

### 7.6 Validation (2026-10-16)

- **Linux, scratch container** (`--scratch-path hydrangea/.build/b7` on a loop-mounted ext4
  image, because swift-certificates does not check out on the case-insensitive share; `-j 2`,
  `--no-parallel`; HEAD plus B7's files): build and test build clean; filtered
  `Resuscitat|Redo|HydrangeaDrill|Standby|Trace` 297 of 297; HydrangeaNodeTests 697 of 697.
  `process-crash-takeover` 0.30 s, `sub-second-path-takeover` 3.30 s; `takeover-redo-clean`
  rerun after 1.4 (steps [5]), `takeover-redo-asks` ask `[networkReach]`.
- **Gates.** No new wire kinds, no ABI change: protocol-abi 541 of 541 byte-identical,
  convergence 549/0; purity adds no hit in B7's files (the tree reads 179/9 because of a
  sibling's `isNucleicControlled` in `HydrangeaNode+Lanes.swift`'s implicit-lock wiring).
- **Darwin** was not run (VMs disabled for the orchestrator), and is left to CI:
`swift build --build-tests -j 2` and
`swift test --skip-build --filter 'Resuscitat|Redo|Standby|StepResume|Attention|RemoteAccess'`
at the repo root.

### 7.7 Still open for B7

- ~~The trace tail on the lane stream (C3 × B5), without which real takeovers mostly ask.~~ Built
  2026-10-16 (§7.5).
- B5's rolling checkpoints in `SessionController`, and the A4/A5 flags on.
- The question on the phone (the Mac chat card is built, §8.2).
- Owner: whether git-dir writes count as outside the worktree (C3 open point 5); default asks.

## 8. Operator surfaces: picker, chat card, designated backup (2026-10-16, uncommitted)

The three app-side pieces B6 and B7 left open. Each has a pure, Sendable model in `NucleicCore`
with Linux tests, and a thin SwiftUI view that has not been compiled or run on Darwin.

### 8.1 The Standby Mac picker

- **Where:** Settings ▸ Hydrangea ▸ Devices ▸ **Standby Mac**, under Peers
  (`Sources/NucleicApp/StandbyMacPicker.swift`, `StandbyMacPickerSection`, inserted in
  `SettingsView`). The model is `StandbyPickerModel` (`Sources/NucleicCore/StandbyPickerModel.swift`),
  fed by `AppStore.standbyPickerModel()` (`AppStore+HydrangeaNode.swift`).
- **What it shows.** A picker whose default is **Automatic** (no pin) and whose other entries are
  the Macs that could stand by. Under it, a sentence: under Automatic, who is standing by now and
  for how many chats (`node.electedStandby(for:)` over `standbySessions()`), or who is next, or
  that nobody qualifies; with a pin, what the pin means right now. A **Macs that can stand by**
  list gives each peer a dot and a line: "Always on · holds all 3 projects · standing by for 2
  chats", or "Not eligible now: is on battery". Projects left out of resuscitation are named
  below it (per-project opt-out visibility), pointing at the project's own setting, which already
  has the toggle (`Sheets.swift`).
- **The facts are the election's hard filters**, read from what the app already holds, with no new
  presence field: a live non-relay connection (`meshPeers`), a presence card that says it can run
  agents, not departing, always on or on AC, not strained, and holding at least one project that
  gets a standby (matched by `ProjectDescriptor.matches`). It does not re-check the lane key
  (`decryptableProjectKeyGenerations`) or per-session coverage; the election does, per chat.
- **The pin** is the existing `Configuration.standbyDeviceID`: choosing a Mac calls
  `AppStore.setHydrangeaStandbyDevice`, Automatic clears it. A pinned Mac that does not qualify, or
  is not a current peer, stays listed and selectable so the pin can be read and cleared; the note
  says the election picks another Mac for each chat until it qualifies.
- The list refreshes every 3 s while the pane is on screen.

### 8.2 The redo-ask card in the chat

- `RedoAskCard` (`Sources/NucleicApp/RedoAskCard.swift`) renders the same `ResuscitationRedoPrompt`
  that Settings ▸ Remote ▸ Interrupted steps lists, under the transcript note that announced it,
  with **Re-run** and **Resume without re-running** calling `answerResuscitationRedo`. One
  insertion in `TranscriptRow.rawEventBody` (a `.note` case, ahead of the plain note) picks the
  note by `ResuscitationRedoPrompt.announces(noteSeq:icon:)`: the question-mark note within two
  events of the sequence the prompt recorded. Answering removes the prompt, so the card and the
  Settings row go together; the Settings section stays.
- Wording lives on the prompt type (`cardTitle`, `cardBody(previousOwner:)`), in
  `ChatAttentionAlerts.swift`, and is tested. `AppStore.resuscitationRedoPrompt(for:)` is the
  accessor.
- The note's own text still says to choose in Settings ▸ Remote ▸ Interrupted steps; it is written
  in `AppStore+HydrangeaNode.swift`'s ask branch, outside this change, and reads slightly off
  beside the card. Reword it when that file is next open.

### 8.3 `designatedBackup` on the monitor's observations

`automaticFailoverObservations` now sets `HydrangeaResuscitationObservation.designatedBackup`
(`AppStore.designatedBackup(covering:summary:)`, in `AppStore+Evacuation.swift`): the evidence's
answer when that Mac covers the session (the owner's elected standby, or this Mac's pin when the
owner names none), else the standby on the owner's last published summary, which the ledger keeps
after the owner dies. The monitor prefers it over `policy.designatedBackupDeviceID` and ignores a
name that is not an eligible member, so a standby that has not published coverage yet cannot win
by being named. Tests: the rule (pure) and the observations from a candidate ledger, with and
without a standby on the summary.

### 8.4 Validation (2026-10-16)

- **Linux:** `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` in `swift:6.3-noble` (with
  `libsqlite3-dev`, `--scratch-path` on the container's own disk) builds clean with these edits, no
  warnings in the touched files. The pure models and their 26 tests (picker, parked edits, redo
  prompt wording) compile and pass in a scratch package against the Hydrangea package. The
  store-level tests (`OperatorSurfaceStoreTests`, the `designatedBackup` cases in
  `HydrangeaResuscitationTests`) and every SwiftUI file were not run: `NucleicCoreTests` and the
  app are Darwin-only.
- **Darwin: not run (VMs disabled).** CI must pass, at the repo root: `swift build --build-tests`;
  the `nucleic-local` build; and
  `swift test --skip-build --filter 'Standby|Parked|Redo|Resuscitat|Settings|RemoteAccess|TraceViewer'`.
- **Still open:** a look at the three views on a Mac (Settings pane layout, the card under its
  note, the sheet), and the phone.

## 9. Pre-spawn contract slice (2026-10-18, committed in 92eab9d5e0)

### 9.1 Contract and policy

`HydrangeaRuntime/Backend/AgentBackendPrewarm.swift` adds the optional `AgentBackendPrewarm`
surface: `prewarm(for:) -> AgentPrewarmHandle`, `promote(_:claimedGeneration:)`, `discard(_:)`.
Promotion authorizes the existing backend to resume; it does not submit input. This preserves
B7's ask-before-redo path. The ordinary `resume` or `resume(at:spec:)` releases the held first
input and forwards the warm process's event stream, with no second launch.

Identity includes session, owner generation, workspace generation, lane operation cursor,
transcript cursor, final checkout path, native path/revision and provider session ID. Adapters
also retain the exact native-file bytes and reject promotion if those bytes changed. Changed
model, effort, container, container environment or path uses the cold path after teardown.

`AgentPrewarmPolicy` reserves before asynchronous preparation, owns at most one process per
session, and requires the elected designation plus staged material. Demotion, project opt-out,
standby loss, material changes and idle expiry discard it, including a pending spawn. The default
idle budget is 60 seconds; the app reads `nucleic.resuscitation.prewarmIdleSeconds` at store
construction. A cancellable expiry task also tears down when polling stops; its sleep is
injectable for tests. An owner that is alive but idle beyond the budget gets no warm process.

Promotion requires exactly owner-generation + 1. The policy refreshes credentials before
authorizing reuse, and the adapter refreshes its host credential port again: changed environment
credentials require a cold launch because a child cannot inherit a replacement environment.
File/proxy credentials can refresh at their existing address. The existing claim and second-path
confirmation are unchanged; automatic failover remains separately opt-in.

### 9.2 Provider paths and evidence

- **Codex:** the ordinary `app-server` launch, `initialize`/`initialized`, then `thread/resume`.
  It waits before `sessionStarted`, step tracking, and `turn/start`. Promotion and subsequent
  resume use that same JSON-RPC connection. A checkpoint resume still submits `input: []`.
- **Claude:** the existing `-p --input-format stream-json --output-format stream-json --resume
  <id>` launch, with stdin held open and empty. No first message or EOF is sent until promotion
  and resume. Direct `send` before the claim is rejected. **Off by default**, via
  `nucleic.resuscitation.claudePrewarm`, because F4 demonstrated promptless continuation but
  did not establish that this open-stdin flag combination is inert.
- **Fake contracts:** `BackendPrewarmContractTests` runs real child processes with scripted
  provider protocols. Codex records initialize/resume without turn/start before the claim and
  one PID through promotion. Claude records no stdin, simulated output/hook/tool activity before
  promotion, then the first user envelope and activity from the same PID. These fakes establish
  the adapter boundary; they do not prove real CLI flag semantics or real provider network use.
- **Cold path:** launch arguments, environment and tool registration are unchanged. No launch,
  environment or registered-tool golden was edited. Protocol ABI, trace and drill corpora were
  not regenerated; the drill's ownership/timing expectations are unchanged.

### 9.3 App wiring

The standby-candidate pass and assignment callback reconcile the policy; automatic-failover
installation and observation sampling do too. `preparedLaneMaterial(for:)` is an additive,
read-only node query. Today it reports a followed checkout/cursor with `nativeFilesStaged: false`
(or nil), so production performs no speculative provider spawn. The host factory can prepare
the normal controller's RunSpec from a private transcript copy once staging is available.

`restoreResuscitatedLane` discards attachments against material that adoption will move.
`activateTransferredSession` checks the persisted local claim, exact identity/path/cursor and
credentials, then passes the warm backend into `reconstructController`; nil retains the existing
factory and missing-plugin error. Activation failure tears down the warm attachment. No model
turn starts at reconstruction or merely at promotion.

### 9.4 Slice 2 and real-CLI acceptance

*Slice 2 is built (2026-10-20, §10); the real-CLI acceptance below is still open.*

The supervisor explicitly accepted this prerequisite-gated first slice. Slice 2 must pre-stage
the lane and native material **at the final path under the standby lease**, depending on C5 P8's
adopt-as-baseline `LaneReplica` option and closing the continuous Codex native-rollout gap above.
The prepared-lane query must return an atomic generation/cursor/native revision, and promotion
must revalidate it after quiescing lane changes. A process attaches to the final path before
promotion; renaming a checkout after attach is not treated as reuse.

*2026-10-19: the C5 P8 half of the prerequisite is built* ([C5 plan §8.13](HYDRANGEA_LEASES_C5_PLAN.md)).
`LaneReplicaOptions.parkRoot` adopts a reset (and every op) into an existing tree without writing
over a local version that differs from the baseline the caller set with
`LaneReplica.adoptBaseline(_:replacing:)`: such a path keeps its version and the lane's is set
aside under `<parkRoot>/<stamp>/<path>` and reported in `LaneReceipt.parked`; the cursor moves on.
`preparedLaneMaterial(for:)` now reads in one step and adds `laneEpoch`, `ownerDeviceID` and
`ownerGeneration`; `nativeFilesStaged` (false) and `workspaceGeneration` (nil) remain slice 2's to
fill. Slice 2 can assume a standby lane opened over the final path need not start empty; it
still has to choose that lane's baseline (a baseline read from the tree itself makes every local
version "known", so the lane overwrites it; to keep local versions the baseline must be the common
ancestor), place the tree there (`laneCheckoutPath`), and close the Codex native-rollout gap. Parking does
not notify the undo journal: a parked path's baseline moves but nothing is journalled, so a
standby that both journals and parks must treat rollback across a parked path as unavailable.

Real-CLI two-Mac acceptance must pin both CLI versions and record process IDs and timestamps:

1. Claude: with a real F4 deferred `PreToolUse` transcript, leave this exact stream-json attach's
   stdin open and empty beyond the idle budget. Observe raw stdout/stderr, hook requests, tool
   side effects and model traffic; **none may continue before the claim**. Test no-prompt/EOF
   checkpoint continuation separately from a held user message. If the CLI resumes eagerly,
   leave the setting off and use cold resume; fake success cannot waive this gate.
2. Codex: prove real `thread/resume` does not start a turn, and same-PID `turn/start` continues
   the staged rollout at the expected checkpoint. Verify refreshed auth is actually consumed;
   reject cached/stale auth and fall back cold if the process cannot reload it.
3. Both: changed workspace/native cursor, demotion, loss, opt-out, expiry and credential rotation
   must terminate the warm process. Kill the owner and exercise the 2 s wired-cut non-takeover;
   promotion still follows the generation CAS and second-path confirmation, with B7 ask honored.
   Record handoff and first-output latency independently. Do not enable automatic failover as
   part of this test or change its default.

### 9.5 Validation

Linux validation uses a scratch `docker.io/library/swift:6.3-noble` container, `-j 2`, the required
archive/compression/SSL/SQLite development packages, and container-local dependency checkouts.
Scratch paths: `hydrangea/.build/b6pre` and `.build/b6pre-root`; index storage is disabled because
the shared filesystem failed index-record creation.

- SDK build passed. The requested `Resuscitat|Standby|Prewarm|Runtime` selection ran through a
  Swift Testing runner linked against the actual compiled test objects: 201 tests, 200 passed,
  one failure in the concurrent P11a `AgentProcessHostTests.largeLineIsNotTruncatedAndStreamContinues`
  extraction (no stdout, 60-second timeout). Normal SwiftPM discovery was blocked by a missing
  index unit on the shared filesystem even with indexing disabled.
- All eight `AgentPrewarmPolicyTests` passed, including a final rebuild/rerun after making
  idle expiry atomic with first-input release. Lifecycle coverage includes changed workspace,
  lane and transcript cursors, generation claims, credential failure and preparation races.
- Both new NucleicCore test files type-check on Linux. Controller-test checking used the real
  support traits without the unrelated fixture loader, whose `Data.split` is ambiguous on
  Swift 6.3 Linux. Fake CLI tests were type-checked, not executed; Darwin execution remains open.
- NucleicCore emitted its module, but a complete root build/type-check remained blocked by
  concurrent P11a `ChildProcess` visibility/module changes and an MCPApprovalServer source
  change during compilation. This is not reported as a passing root build.
- Convergence: **549 PASS / 0 DRIFT**. Purity: **180 hits / 8 unclassified**, zero stale entries.
  Launch/environment/tool goldens and ABI/trace/drill corpus contents are unchanged by B6;
  `NUCLEIC_UPDATE_DRILL_SCENARIOS` was not used. `git diff --check` passed.

The scratch build directories and container are removed after validation. No VM, commit or
real-provider end-to-end run was performed.

Darwin is deferred to CI (no VM used by this worker):

```sh
NUCLEIC_CHANNEL=dev swift build --build-tests -j 2
NUCLEIC_CHANNEL=dev swift test --skip-build --filter 'Prewarm|FakeClaudeContract|CodexStepBoundary|ClaudeStepBoundary|Resuscitat|Standby|BackendLaunchGolden|AgentEnvironmentGolden|RegisteredToolListGolden'
swift test --package-path hydrangea -j 2 --filter 'Resuscitat|Standby|Prewarm|Runtime'
```

## 10. Slice 2: staging at the final path (2026-10-20, uncommitted)

Slice 2 builds on C5 P8 ([C5 plan §8.13](HYDRANGEA_LEASES_C5_PLAN.md)): the adopt-as-baseline
replica option and the one-step `preparedLaneMaterial` read. No new wire kind and no new wire
field: the standby "lease" is the existing standby assignment (the owner's summary names this host)
plus the existing `.standby` follow role.

### 10.1 Where the lane lives

- **The path.** When the owner's summary names this host its standby (B6's election), the lane is
  staged at the session's final path: the `<worktree base>/<slug>` the resuscitator restores to,
  `slug` being the branch without `nucleic/`, else the session ID. The node asks the host through
  a new defaulted delegate method,
  `HydrangeaConvergenceHostDelegate.standbyStaging(project:session:branch:)`, which returns a
  `HydrangeaStandbyStaging`: the worktree path and a `nativePlacement` closure. Nil, the default,
  keeps B5's placement (`laneCheckoutPath`, `<worktree base>/.lanes/<session>`).
- **When it does not stage.** It never stages for the "Standby Mac" fallback (a summary naming
  nobody), when the host answers nil (`nucleic.resuscitation.stageAtFinalPath` = false, no local
  project for the namespace, an unsafe slug), after the lane made way for an arriving transfer at
  this owner generation, or when something that is not this lane is already at the path (a chat
  of this host's, an arrival, a leftover). The lane then follows unstaged; a staged lane is never
  adopted into a tree it did not create.
- **Bookkeeping.** A staged lane's state is `<convergence>/staged/<session>/`, apart from unstaged
  lanes' `lanes/`, with `staging.json` (the tree path and the workspace generation) written before
  the tree exists, so a tree at the path without a record is never this lane's. A record whose tree
  has gone (removed by hand, or by an activation's cleanup) is dropped and the lane starts over.
  Parked lane versions go to `<convergence>/standby-parked/<session>/`, outside the state.

### 10.2 The baseline: the common ancestor

The staged replica runs with `LaneReplicaOptions(journal: true, parkRoot:)`. Its baseline is its
own last applied state (`lane.json`): what the standby already has, never a reading of the tree.
A fresh lane starts from an empty tree it created, so its first reset writes everything. After
that a path whose local version is neither what the lane last applied there nor what the lane now
puts there is parked: the local version stays, the lane's is set aside whole, and the cursor moves
on (`LaneReceipt.parked`, kept per session in `stagedParked`, `stats.standbyParked`, a log line). A
reset after a long gap is adopted the same way against that state. Parking does not notify the undo
journal, so a park since the last accepted checkpoint makes a promotion keep the tip instead of
rolling back (`parkedSinceCheckpoint`).

### 10.3 Native staging and the prepared material

- After every frame and on every pass, the staged lane copies its native file (the one its
  accepted checkpoint names, else the only one, else the newest) to where the backend resumes it
  from the final path, as the host's `nativePlacement` names it: Claude's JSONL in the CLI's
  project directory for that path (`~/.claude/projects/<dir(final)>/<id>.jsonl`), a Codex rollout
  at its own path under `CODEX_HOME`. A file that only grew is appended to, so a process holding it
  keeps the same file; otherwise it is replaced whole. Unchanged size and modification time cost
  nothing. A sandboxed project stages no native file (its CLI home is per chat).
- `preparedLaneMaterial(for:)` now fills `nativeFilesStaged` (true once the lane is settled, has no
  partial path, and the placement holds the lane's whole copy), `nativePath`, `nativeRevision`
  (SHA-256 of those bytes), `backendSessionID` (from the file's name) and `workspaceGeneration`. The
  generation moves when the tree is placed afresh, when a reset completes, and when an in-place
  promotion is put back. Any lane not staged reports `nativeFilesStaged: false`, as before.
- With that, the slice-1 policy's fail-closed check passes for an elected standby of a session
  whose owner was active within the idle budget, and the app prepares the warm backend with
  `run.worktree` = the final path (`reconcileStandbyPrewarm`, unchanged apart from its comment).

### 10.4 Promotion in place, demotion, transfers

- **In place.** `HydrangeaLaneAdoption` skips the move (and the move back on abort or on a branch
  failure) when the lane is the destination, leaves a native placement that is already byte for
  byte what it would write alone (same inode), and reports `Adopted.inPlace`;
  `HydrangeaLaneRestore.inPlace` carries it to the resuscitator. `restoreResuscitatedLane` keeps
  the warm attach only when the staged material matches its identity exactly (path, owner
  generation, lane cursor, workspace generation, native revision); `promotedStandbyBackend` compares
  the paths canonically.
- **The resuscitator** (`stagedLane` and `yieldStagedLane`, defaulted environment hooks the app
  wires to `node.stagedStandbyLane` and `node.yieldStagedStandbyLane`): a staged lane at the
  worktree path is not cleared as a crashed attempt's leftover; a failure after an in-place adoption
  puts the lane back and removes only the transcript the attempt placed (`discardAttempt`); a
  restore that does not use the lane (shards, branch) asks it to give the path up first.
- **Demotion** (the owner names another standby, or its owner or generation moves) sets the staged
  lane down: following stops, the tree and state stay where they are, so nothing local is lost, and
  a re-election resumes it by cursor with no reset. The warm process goes because the prepared
  material does (the policy's demotion path). A set-down lane goes once the ledger no longer offers
  the session: removed, or moved aside whole to `<convergence>/standby-set-aside/` and unlinked from
  git when it kept a local version.
- **An arriving transfer** of the same session needs that path. The node wraps the host's transfer
  repository (`HydrangeaStagedLaneYieldingRepository`, bound through
  `HydrangeaStandbyAssignments.stagedLaneYield` when the lane service starts): before
  `stageWorktree`, a staged lane at the destination makes way (removed, or moved aside when it kept
  a local version) and is not staged again at that owner generation.

### 10.5 The Codex rollout on the lane (§7.5's gap)

The owner's lane now streams a Codex chat's rollout as it streams Claude's JSONL. The app's
`hydrangeaLaneNativeTranscript` answers a `.codex` session with the rollout path its backend
reported for the thread (`sessionStarted.nativeTranscriptPath`, kept as
`Session.nativeTranscriptPath`), else the thread's `rollout-…-<thread>.jsonl` found under this
Mac's `CODEX_HOME` (`AppStore.locateCodexRollout`, remembered once found, a miss retried after
30 s). `nativeTranscript(_:)` names it on the lane by its path under `CODEX_HOME`
(`CodexAppServerBackend.laneRolloutRelativePath`), and a standby stages it at the same path under
its own `CODEX_HOME` (`CodexAppServerBackend.stagedRolloutPlacement`, which also reads the thread
from the file name), where `thread/resume` and the A5 checkpoint resume look for it.

Replication is continuous: the lane's native tail polls the file within 50 ms of a transcript
append, on every 1 s pass and before every fence, so the standby trails by that cadence. At a
step boundary the fence carries the native cut (`fenceCompletedSteps` now finds a location for
Codex too), and a fence is accepted only with those bytes, so at every accepted boundary the
standby holds the rollout through it. Not covered: a containerized Codex run (its rollout lives
in the container's `CODEX_HOME`, which the host neither reads nor stages into), and sandboxed
projects (no native staging at all).

### 10.6 Tests

- `HydrangeaNodeTests/Convergence/HydrangeaNodeLanesStagingTests.swift` (7), on the lane fake mesh:
  staged at the final path with a differing local file parked (local kept, the lane's version set
  aside, the untouched file following the owner, the tree ID the owner's, and the promotion keeping
  the tip across the park); the Standby Mac fallback and a taken path never stage; promotion at the
  staged path moves nothing (directory and native inode unchanged, native appended in place, branch
  attached); an aborted in-place promotion keeps the tree, follows again and moves the workspace
  generation; demotion sets the tree down, re-election resumes by cursor with no reset, and leaving
  the ledger removes it; an arriving transfer succeeds once the staged lane yields (and fails
  without the decorator), and the session follows unstaged after; a Codex rollout written mid-turn
  is staged on the standby, appended to the same file, by the next step boundary, with the fence's
  native cut accepted.
- `HydrangeaNodeTests/Resuscitation/HydrangeaResuscitatorStagedLaneTests.swift` (3): a staged lane at
  the final path is not cleared and is adopted in place; a failed activation puts it back and
  leaves the tree; a restore that does not use it asks it to make way first.
  `DrillResuscitationPorts.resuscitator` gained the two optional hooks.
- `HydrangeaConvergenceTests/LaneAdoptionInPlaceTests.swift` (2): in-place adoption and abort leave
  the directory (same inode) and roll back and forward in place; a byte-identical native placement
  keeps its inode and a different one is replaced.
- `HydrangeaRuntimeTests/AgentPrewarmPolicyTests` (+1): staged material read the same on every pass
  keeps one process; a lane cursor move replaces it; the promotion hands back the warm backend
  itself.
- `Tests/NucleicCoreTests/PrewarmStandbyStagingTests.swift` (3, Darwin only): the Codex rollout's
  lane name and staged placement, the `CODEX_HOME` lookup and its miss window, the path checks.
- Mutation checks: staging without `parkRoot`, adoption without the in-place skip, and the
  resuscitator without the staged check each fail exactly their tests.

### 10.7 Validation (2026-10-20)

- **Linux**, scratch `swift:6.3-noble` container, container-local copy, `-j 2`, `--no-parallel`, a
  disposable manifest keeping three test targets:
  - SDK build and test build clean;
  - `Staging|StagedLane|InPlace|AgentPrewarmPolicy`: 23 of 23;
  - `Resuscitat|Standby|Prewarm|Lane|Parked|HydrangeaConvergenceTests|HydrangeaDrill|InPlace|Staging`:
    253 of 253;
  - `HydrangeaNodeTests|HydrangeaConvergenceTests|AgentPrewarmPolicy` on the final tree: 880 tests,
    879 pass; the one failure, `HydrangeaPersistenceStartupGateTests`, reads the app's `Sources/`,
    which the hydrangea-only copy does not have.
  - An earlier run on a mid-edit tree failed two C5 lease mesh tests (P8 edit-then-format, P9
    stamps) in a sibling's in-flight work; with slice 2's staging paths disabled they failed the
    same way, and they pass on the final tree.
- **Gates.** No new wire kind or field: protocol-abi 541 of 541 byte-identical, convergence 549
  PASS / 0 DRIFT, purity 180 hits / 8 unclassified (unchanged). No golden, corpus or drill scenario
  changed; `NUCLEIC_UPDATE_DRILL_SCENARIOS` was not used.
- **NucleicCore**: see §10.8.
- **Darwin: not run** (no VM for this worker). CI, at the repo root:

```sh
NUCLEIC_CHANNEL=dev swift build --build-tests -j 2
NUCLEIC_CHANNEL=dev swift test --skip-build --filter 'Prewarm|Resuscitat|Standby|ProjectConvergence|BackendLaunchGolden|AgentEnvironmentGolden|RegisteredToolListGolden'
swift test --package-path hydrangea -j 2 --no-parallel --filter 'Staging|StagedLane|InPlace|Resuscitat|Standby|Prewarm|Lane|Parked|Lease|HydrangeaConvergenceTests'
```

### 10.8 NucleicCore

`NUCLEIC_CHANNEL=dev swift build --target NucleicCore -j 2` at the repo root, in the same
container on a container-local copy of the tree (siblings' in-flight edits included), builds
clean, with no warning in the touched regions. `PrewarmStandbyStagingTests.swift` type-checks
against that module (`swiftc -typecheck`, `@testable import NucleicCore`); it was not executed,
since `NucleicCoreTests` runs on Darwin only. The app-side code paths (`standbyStaging`, the Codex
branch of `hydrangeaLaneNativeTranscript`, `restoreResuscitatedLane`'s exact-match check, the
resuscitator hooks in `makeHydrangeaResuscitator`) are compiled, not exercised: they need the
Darwin store fixtures.

### 10.9 What remains for B6 to be done

- **Real-CLI two-Mac acceptance** (§9.4 items 1–3), now runnable because production prewarm is
  live for Codex; Claude stays off until item 1 passes.
- **Darwin CI** for slices 1 and 2.
- **Warm-process churn: done.** The identity includes the lane cursor and native revision, so
  the policy now holds the existing warm process while the material changes and replaces it only
  after the new identity has held still for `AgentPrewarmPolicy.Configuration.settleInterval`
  (default 10 s; `0` restores immediate replacement). Each change restarts the window and each
  replacement does too, so a process is replaced at most once per interval. A promotion during the
  window promotes only an exact identity match, else the cold backend runs. The window is judged on
  the `now` each reconcile pass is given, so a replacement lands on the first pass after the
  interval, not on a timer. The app passes no override (default applies; no settings key added,
  since the construction site is in `AppStore.swift`).
- **Set-down lanes across a restart.** The set-down list is in memory: after a restart a set-down
  lane resumes if this host is elected again, and is otherwise left on disk.
- **Upgrade path.** A lane followed unstaged (the B5 fallback, or a pre-slice-2 run) is not moved
  to the final path until it is reopened (a restart, or the owner or generation moving).
- **Containerized Codex and sandboxed projects** stage no native file, so they never prewarm.
- **A transfer aborted after the lane yielded** leaves the session unstaged until its owner
  generation moves.
- The prepared workspace image (C1), the F4 follow-up for Claude cuts, and decision 5's default
  after the hardware run, as before.

**What the two-Mac drill must confirm:** the elected standby's lane appears at
`<worktree base>/<slug>` (not `.lanes/`) with the native file at the Claude or Codex path; a local
edit on the standby survives an owner edit of the same file (parked, set aside under
`standby-parked/`); `preparedLaneMaterial` reports staged and a Codex warm process starts with
`cwd` = the final path; killing the owner promotes with `Adopted.inPlace` (no rename, same inode)
and the same PID takes the first input after B7's decision; a 2 s wired cut neither promotes nor
tears the staged tree down; re-electing another standby tears the warm process down and leaves the
tree; "Bring it here" to the standby succeeds after the lane yields; and handoff and
time-to-first-output are recorded separately, with both CLI versions pinned.
