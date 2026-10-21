# Nucleic — Agent Resuscitation (Hydrangea)

> **Decisions (2026-10-05).** The owner settled the questions that blocked implementation. Where
> older text below disagrees, these win:
> 1. **Order.** The fence (§10 item 1) is built now, alongside AGENT_EVACUATION E1–E4. It does
>    not wait for evacuation to ship.
> 2. **Pre-fence owners are never resuscitated.** A session is eligible only if its owner's last
>    `SessionSummary` carried the ownership stamp (§5 item 2). A build that sends the stamp also
>    runs the demotion path, so a returning host of that build steps down. A pre-fence build
>    would not, so its sessions stay unrescued until it upgrades.
> 3. **Shards from day one.** Manual Resuscitate (§10 item 2) restores code from Hydrangea shards,
>    so HYDRANGEA_SHARDING phase 4 is part of item 2. Committed and pushed git is only the
>    fallback when no shards are held (§6.3 step 4).
> 4. **No offline override.** Manual Resuscitate is offered only after the relay confirms the
>    owner is gone (§6.1). A user cannot assert "it's dead" past an unreachable relay.
> 5. **Macs are rescuable by default.** `canBeResuscitated` defaults on for Macs as well as
>    runners, with a per-project opt-out. Automatic failover stays separately opt-in (§9).
> 6. **Resume spike before item 2.** The native-transcript memory-carry spike (`claude --resume`
>    from the shard `nativeTranscript`, including a mid-turn snapshot) runs alongside the fence.
> 7. **A returning original discards.** A superseded host that returns mid-turn interrupts,
>    tombstones as "Moved to <host>", and drops what it produced after the claim (§4.2). This is
>    a documented, bounded loss.
> 8. **Generation baseline is 1, not 0.** Every shard head already written carries the
>    placeholder generation 1, and a lower generation never advances a head (SHARDING §10). So a
>    session's first generation is 1, and existing rows back-fill to 1 (§4.1, §4.3).

> **Platform decisions (2026-10-08).** These extend the decisions above; see
> [HYDRANGEA_PLATFORM_PLAN.md](../hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md) B4–B7.
> - **Warm standby for every live session** whenever an always-on or AC peer can hold the
>   project (per-project opt-out). The standby keeps the worktree lane, transcript and latest
>   step checkpoint live, and promotes by claiming generation+1 under the fence.
> - **Two detection tiers** replace `T_dead` (45 s) as the only mode: about 2–5 s in general, and
>   sub-second on qualifying low-latency direct paths (same LAN or wired, measured RTT/jitter,
>   both ends on AC). Promotion after detection is millisecond-scale. `T_dead` remains the
>   fallback for sessions with no standby.
> - **Redo policy:** the standby re-runs the interrupted step automatically unless the trace shows
>   it reached the network or wrote outside the worktree; then it asks the owner.
> - **Open:** decision 5 keeps automatic failover opt-in. The platform plan proposes turning it
>   on for standby-covered sessions; that is not yet decided.

> **B6 note (2026-10-15, uncommitted): warm standby built; automatic failover still opt-in.**
> Plan and as-built record:
> [HYDRANGEA_WARM_STANDBY_B6_PLAN.md](../hydrangea/docs/HYDRANGEA_WARM_STANDBY_B6_PLAN.md).
> - **Election.** Each owner elects a standby per live session (`HydrangeaStandbyElection`): a
>   peer on a live direct path, on AC or always on, holding the project and its lane key, not
>   strained or departing. The "Standby Mac" pins it when it qualifies; then the incumbent; then
>   another failure domain, lower RTT, always on, lower load, device ID. The owner stamps it on
>   `SessionSummary.standbyDeviceID`, and a host follows a lane when that names it. A project
>   that opts out of resuscitation gets no standby.
> - **Second-path confirmation** (owner decision 2026-10-14). A silent qualified path no longer
>   promotes by itself. Within 1 s the winner asks the relay every 250 ms; an absence promotes at
>   once. Otherwise the silence must outlast the general tier's debounce (3 s with a standby, 45 s
>   without) before promotion. A dead host's relay socket lingers until the relay's ping timeout,
>   so a power-loss death on a wired path now promotes in about 3.3 s rather than 0.3 s.
> - **`.lane` code source.** §6.3's worktree restore tries the standby's lane first. Claude keeps
>   the tip (no rollback until the F4 follow-up spike passes); Codex rolls back to its last
>   checkpoint. The native file is placed from the lane's verified copy. The adoption is committed
>   on activation and put back on any failure. `HydrangeaSessionResuscitator.codeSource(of:)`
>   records lane, shards or remote.
> - **Still open:** B7's redo policy (re-run unless the trace shows network or outside-worktree
>   writes); pre-spawned backends and the prepared workspace image; the default for decision 5.

> **B6 pre-spawn note (2026-10-18, uncommitted).** The SDK warm-process contract and elected-only
> policy cover both providers: Codex initializes and resumes its thread without `turn/start`;
> Claude holds the first stream-json stdin message/EOF and defaults **off** pending real-CLI
> inertness validation. Promotion authorizes same-process reuse only after the existing claim
> and credential refresh; B7 still decides when to resume. Demotion, opt-out, loss, changed
> workspace/native cursor and a configurable idle budget (60 s default) tear down the process.
> Production pre-spawning remains **prerequisite-gated**: the read-only prepared-lane query
> reports no native material staged at the final path. Slice 2 must stage it under the standby
> lease (C5 P8 baseline adoption and continuous Codex rollout delivery). Automatic failover and
> second-path confirmation are unchanged. See [B6 §9](../hydrangea/docs/HYDRANGEA_WARM_STANDBY_B6_PLAN.md#9-pre-spawn-contract-slice-2026-10-18-uncommitted)
> for fake evidence, the explicit real-CLI acceptance gate and Linux/Darwin validation.

> **B6 slice-2 note (2026-10-20, uncommitted): staging at the final path.** An elected standby
> (the owner's summary names it; the "Standby Mac" fallback never stages) keeps the session's lane
> at the session's final worktree path, `<worktree base>/<slug>`, adopting into it against the
> lane's own last applied state: a differing local version is parked, never overwritten. The
> native file is staged where the backend resumes it (Claude's JSONL; a host-run Codex rollout,
> which the owner's lane now streams continuously and every step fence waits for), so
> `preparedLaneMaterial` reports it staged with a revision and workspace generation, and the
> slice-1 policy prewarms for real. Promotion adopts the lane in place: no rename, and a
> byte-identical native file left alone. Demotion sets the lane down without removing it; an
> arriving transfer of the session makes it yield first. On by default (owner decision
> 2026-10-20; `nucleic.resuscitation.stageAtFinalPath` = false turns it off). Claude prewarm and
> automatic failover stay opt-in; no wire change. Darwin and the real-CLI two-Mac acceptance are
> open. See [B6 §10](../hydrangea/docs/HYDRANGEA_WARM_STANDBY_B6_PLAN.md#10-slice-2-staging-at-the-final-path-2026-10-20-uncommitted).

> **B7 note (2026-10-16, uncommitted): re-run or ask after a takeover.** Record:
> [HYDRANGEA_WARM_STANDBY_B6_PLAN.md §7](../hydrangea/docs/HYDRANGEA_WARM_STANDBY_B6_PLAN.md).
> - **Decision** (`HydrangeaRedoPolicy`, pure, in the node): once a takeover is active, a lane
>   rolled back to a backend checkpoint has the steps after it judged from the trace (C3 N5). It
>   re-runs unless the trace shows network reach, a write outside the worktree (git-dir writes
>   included by default) or a credential read; it asks with `traceUnavailable` whenever the trace
>   cannot vouch for a step that can act (no trace, no data for the step, unknown evidence).
> - **App:** a re-run goes through A5's step resume (`SessionController.resumeAfterHandoff`); an
>   ask lists the chat under Settings ▸ Remote ▸ Interrupted steps with Re-run / Resume without
>   re-running, notes the reasons in the chat and plays the blocked cue. Nothing runs until the
>   user answers. Delivery is `HydrangeaResuscitationRedoDelegate`; no wire change.
> - **Drills:** `takeover-redo-clean` (re-run) and `takeover-redo-asks` (ask, network reach); the
>   `processCrash` fault promotes a wired standby in 0.3 s (`process-crash-takeover`) against
>   3.3 s for a power loss.
> - **Today** a real standby holds only sealed trace segments, so an interrupted tool step reads
>   `unknown(openTail)` and asks; and with no rolling checkpoints from the app yet, a takeover has
>   nothing to re-run from and waits for the user as before. Open: the trace tail on the lane,
>   B5's rolling checkpoints, a chat card for the question.

> **Status (2026-10-12): fence and manual reconstruction built; B4 general-tier node control
> plane implemented.** `HydrangeaResuscitationMonitor` owns detection and election on the injected
> clock and drives the resuscitator through an atomic activation port. Automatic failover stays
> opt-in per project (decision 5); B6 revisits the default for standby-covered sessions. App
> adoption of the new activation port, the item 2 native-resume shipping gate, and the live
> wiring of the (built, drill-passing) sub-second tier remain follow-ups (§10). This doc specifies automatic failover
> of live agent sessions across the Hydrangea mesh: when the host/runner that owns a running
> session goes offline, another eligible host reconstructs and resumes that session from the
> data already streamed over the mesh — the mirrored transcript, the agent's native `--resume`
> memory, and the durable git state — **without the dead host's cooperation**. Design derived
> from a 4-lane code reconnaissance of the transcript-mirror, session-transfer, presence/
> fencing, and git-durability subsystems (exact seams cited inline).
>
> Scope decisions locked for the first implementation wave: **(1)** target model is
> **automatic failover** (elected, single-flight, fencing-guarded), with a manual "Resuscitate"
> action shipped first as the proving rung; **(2)** the first wave recovers **transcript +
> agent `--resume` memory + committed/pushed git state**; preserving *uncommitted* working-tree
> edits is a scoped follow-up deliberately deferred — originally sketched in §7 as a
> checkpoint-bundle stream, **now redesigned and specified as the Hydrangea shard layer in
> [HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md)** (encrypted, content-addressed shards of the repo
> delta + worktree/index snapshots, replicated to a deterministic replica set). §7 below is
> kept as a superseded stub.
>
> **Status update (2026-09-26): the substrate is built; resuscitation itself is not.** The shard
> layer ships every [HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md) phase except phase 4, which is
> the integration into this doc. So each dirty worktree is snapshotted about every 20 s, and the
> native transcript is mirrored to the replica set. Nothing in §4–§6 exists yet: not the fence
> (`ownerGeneration` is still the constant 1,
> [`HydrangeaService.swift:250`](../Sources/NucleicCore/Hydrangea/HydrangeaService.swift)), not
> detection or election, and not the reconstruction path. Two directions have changed since this
> draft:
> 1. **Layer.** The owner placed this work at the Hydrangea SDK layer (`HydrangeaNode`), so the
>    types marked "new, in NucleicCore" below (`ResuscitationMonitor`, `SessionResuscitator`)
>    belong in `hydrangea/`. Nucleic supplies product policy through delegates.
> 2. **Role.** This is now the *reactive* half of continuity.
>    [AGENT_EVACUATION.md](AGENT_EVACUATION.md) is the proactive half: a host that knows it is
>    leaving moves its own sessions first. Resuscitation covers sudden loss, plus whatever an
>    evacuation strands. The rule is "evacuate first; resuscitate only what couldn't leave."
>
> **Drills (2026-09-27).** [AGENT_EVACUATION R19](AGENT_EVACUATION.md#r19-drills-rehearsing-emergencies)
> specifies a developer tool that rehearses sudden loss by crashing, freezing and partitioning hosts
> on a disposable mesh. §10 and §12 say which drill scenarios ship with which items here.
>
> Code anchors in §1–§10 predate 2026-09 unless marked, and many have moved. §11 has current ones.

Builds on [MESH_TRANSFER.md](MESH_TRANSFER.md) (the transfer engine whose **destination half** is
reused verbatim), [HYDRANGEA_RUNNER.md](HYDRANGEA_RUNNER.md) (the runner-pool epoch fence this
generalizes to session grain), and [CLOUD_RUNTIME.md](CLOUD_RUNTIME.md) (§3.5, the R2 checkpoint
whose mesh analogue §7 becomes). Where MESH_TRANSFER is a *cooperative, source-driven* handoff,
this doc is its *unilateral, source-dead* counterpart.

---

## 0. Thesis

**Session Transfer already moves a live session between hosts. Agent Resuscitation is the same
destination-side reconstruction, driven when the source is dead instead of when the source
volunteers.** The two differ only in who produces the payload and how the single-writer
invariant is protected:

| | Session Transfer (built) | Agent Resuscitation (this doc) |
|---|---|---|
| Source host | **alive**, drives a 2-phase commit | **dead / unreachable** |
| Payload producer | live source packages a git bundle + transcript ([`SessionHydrangeaCopy`](../Sources/NucleicCore/Transfer/SessionCopy.swift)) | a surviving mesh member reconstructs from its **local mirror** + the git **remote** |
| Trigger | user picks "Move to Mac" | host confirmed **offline** → elected resuscitator claims |
| Single-writer safety | cooperative `movedToDeviceID` tombstone written by the live source | **new per-session owner-generation fence** — the returning original detects supersession and goes inert *before it writes* |
| Destination code | importer, staging, `createFromTransfer`, `activateTransferredSession`, stranded-recovery | **the same code, unchanged** |

The reconnaissance confirmed the enabling fact: **a sibling Mac already holds everything a
`reconstructController` call needs**, mirrored proactively and byte-faithfully, before any host
dies. Resuscitation is therefore mostly *wiring existing primitives together behind a fence*,
not a new data path — plus one genuinely new safety primitive (the session epoch) and one
deferred fidelity subsystem (the worktree checkpoint).

---

## 1. What the mesh already holds (the reconstruction substrate)

Everything below is **implemented today** and is what resuscitation reads instead of a live
source.

- **Full canonical transcript, byte-faithful, persisted.** Every Mac runs
  [`TranscriptSyncCoordinator`](../Sources/NucleicCore/Mirror/TranscriptSyncCoordinator.swift)
  (wired at [`AppStore.swift:17010`](../Sources/NucleicCore/AppStore.swift)), which reconciles
  each active session's tip (`SessionSummary.lastSeq`) against the local mirror and backfills
  the gap owner-first (`sync` `:87-136`, `orderedCandidates` `:280-285`).
  [`TranscriptMirrorStore`](../Sources/NucleicCore/Mirror/TranscriptMirrorStore.swift) persists
  `<root>/<sourceDeviceID>/<sessionID>/transcript.jsonl` (`:175-179`) with **header as line 0 +
  every event verbatim** through `TranscriptWriter.appendVerbatim` (`writeFull` `:72`, `append`
  `:101`), preserving source-assigned seqs. `heldSeq` (`:43`) is rebuilt by scanning on launch,
  so the mirror survives restarts. The host can already re-serve this mirror — it is fallback #3
  in [`AppStore.transcriptEvents`](../Sources/NucleicCore/AppStore.swift) (`:19473`, mirror tier
  `:19524`). *(Anchors in this bullet re-derived from HEAD 2026-08-15; the previous values —
  `AppStore.swift:8255`/`:9457` and the store/coordinator offsets — predate Phase 5. Both mirror
  files now also exist as convergent package twins under
  `hydrangea/Sources/HydrangeaMirror/`, and the line numbers above hold in either copy.)*
- **The agent's native `--resume` id and worktree shape.** The mirrored **header** carries
  `SessionHeader.backendSessionID` ([`SessionHeader.swift:17`](../Sources/NucleicCore/Transcript/SessionHeader.swift)),
  `worktree` (`:18`), `model` (`:19`), and `nativeTranscriptPath` (`:20`). A Mac that mirrored a
  session durably holds the id needed for `claude --resume`.
- **Session metadata gossip.**
  [`SessionSummary`](../Sources/NucleicProtocol/Sync/WireMessages.swift) (`:444-510`) carries
  `model`/`effort`/`auto`/`autoShip`/`shipBranch`/`branch`/`projectID`/`projectName`/`status`/
  `lastSeq`/`title`/… — enough to redraw the session and re-configure the backend.
- **The wire verb to pull any gap.**
  [`fetchTranscript`](../Sources/NucleicProtocol/Sync/TranscriptSyncMessages.swift) (`TranscriptFetch`
  `:27`, `TranscriptChunk` `:52`, `TranscriptFetchComplete` w/ `headerJSON` `:77-81`,
  `TranscriptUnavailable` `:96`), gated on `WireCapabilities.canSyncTranscripts`.

**Two substrate limits that shape the design:**

1. **Only Macs (and other hosts) mirror faithfully; phones do not.** iOS persists a header-less,
   1500-event tail (`SessionCache`, "a projection cache, never canonical state") and drops
   `TranscriptFetchComplete.headerJSON` on the floor
   ([`HostConnection.swift:641-645`](../ios/NucleicRemote/NucleicRemote/Models/HostConnection.swift)).
   **A phone can never be a resuscitation source.** Only members advertising a new
   `canResuscitate` capability (Macs, runners) are.
2. **The native transcript is *not* proactively mirrored.** `backendSessionID` (the id) rides the
   header, but the native `<backendSessionID>.jsonl` file the CLI actually resumes from
   ([`TransferChannel.swift:116-132`](../Sources/NucleicCore/Transfer/TransferChannel.swift)) is
   only shipped inside a *live* transfer package (`.nativeTranscript` item), never mirrored. So
   first-wave resuscitation restores agent memory via the **fresh-context fallback** the importer
   already implements (`SessionTransferImporter.swift:368-390`): the id is dropped, and the agent
   re-primes from the Nucleic transcript, which is fully present. Proactively mirroring the native
   file to lift this to true `--resume` fidelity is §7 follow-up.

   *Update 2026-09-26: the mirroring half is done.* The shard layer's `nativeTranscript` stream
   now replicates the native file, and `HydrangeaRestore.restoreNativeTranscript`
   ([`HydrangeaRestore.swift:347`](../Sources/NucleicCore/Hydrangea/HydrangeaRestore.swift))
   reassembles it and returns the id to resume with (HYDRANGEA_SHARDING §9.1 step 7). Nothing
   calls it for a rebuild yet; that is SHARDING phase 4. Until then the fresh-context fallback
   applies. It now lives at `SessionTransferImporter.swift:519`, where the id is kept only if a
   payload that restores the backend session was placed.

---

## 2. The three gaps a dead source forces

### 2.1 Uncommitted git work is not durable off the dying host

The load-bearing constraint. Agent edits are **uncommitted mid-turn** — commits are deferred to
ship time ([`WorktreeManager.swift:717`](../Sources/NucleicCore/Git/WorktreeManager.swift)); there
is **no periodic WIP commit, no `nucleic/*` ref push, and no R2 checkpoint** (all three are
`CLOUD_RUNTIME.md` §3.5 *plans*; nucleicd's SIGTERM handler is a clean shutdown only,
[`Nucleicd.swift:219-236`](../Sources/nucleicd/Nucleicd.swift)). A session commits onto its
`nucleic/<slug>` branch at exactly three synchronous call sites — ship/integrate
(`SessionController.swift:1667`), transfer quiesce (`AppStore.swift:9194`), archived-worktree
reclaim (`WorktreeManager.swift:913`) — and even those pushes stay in the host's local `.git`
(only `createPR` pushes to a remote, `WorktreeManager.swift:673-703`).

**Consequence:** with no new machinery, resuscitation recovers only work that was previously
committed *and pushed* (integrate-then-push or a PR), plus the last common ancestor `baseSHA`.
Live working-tree edits at the instant of death are gone. The first wave **states this honestly**
(§8) and recovers the transcript + agent memory so the resumed agent can *redo* the lost edits
from its own recollection; the gap is closed by the **Hydrangea shard layer**
([HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md)) — cadence snapshots of each dirty worktree, sharded
content-addressed across the mesh, restorable to within one snapshot interval (RPO ≈ 20 s).

*Update 2026-09-26.* The shard layer's producer now runs. `HydrangeaSnapshotter` captures every
dirty worktree on the D8 cadence: 20 s while dirty, backing off to 2 min, and always at a turn
boundary ([`HydrangeaCadence.swift:8`](../Sources/NucleicCore/Hydrangea/HydrangeaCadence.swift)).
It anchors each snapshot on hidden `refs/nucleic/hydrangea/…` refs, never on the session branch.
So the data this section says is lost now survives on the replica set. What is still missing is
the path that restores it after an owner dies (SHARDING phase 4). Three statements above still
hold:
- There is no periodic WIP commit on the session branch.
- The transfer quiesce is best-effort. It is now
  [`AppStore.swift:25050`](../Sources/NucleicCore/AppStore.swift), a
  `try? finalize(commit: .auto(…))`.
- `nucleicd`'s SIGTERM handler is still a clean shutdown only
  ([`Nucleicd.swift:256-273`](../Sources/nucleicd/Nucleicd.swift)). It neither takes a final
  snapshot nor moves its sessions. Moving them first is specified in
  [AGENT_EVACUATION.md](AGENT_EVACUATION.md) R4 and R18.

### 2.2 There is no per-session fencing epoch in the Swift core

The single-writer invariant ([MESH_TRANSFER.md](MESH_TRANSFER.md) locked invariant #1) is upheld
today only by the **cooperative** `movedToDeviceID` tombstone
([`Session.swift:122`](../Sources/NucleicCore/Session.swift); `loadSessions` refuses to rebuild a
moved session, [`AppStore.swift:1374-1376`](../Sources/NucleicCore/AppStore.swift)) plus the
in-memory `transferringSessions` single-flight guard (`AppStore.swift:1181`). That tombstone is
written on the **source** row by the **live** source during a 2-phase commit. A *dead* source
never writes it — so if a resuscitating host simply rebuilds the session and the original later
returns (it was partitioned, not destroyed), **both would be live writers**: split-brain.

*Update 2026-09-26.* The argument is unchanged, but the anchors moved:
- The tombstone field is [`Session.swift:165`](../Sources/NucleicCore/Session.swift).
- `loadSessions` is at [`AppStore.swift:4246`](../Sources/NucleicCore/AppStore.swift), and its
  `movedToDeviceID` guards are at `:4258` and `:4282`.
- The in-memory `transferringSessions` set no longer exists. SDK Phase 4 replaced it with a
  node-mediated claim, `HydrangeaTransferClaimAuthority`. The app reads it through
  `sessionIsTransferClaimed` (`AppStore.swift:2621`, a view of `transferClaimSnapshot`).
  Wherever this doc says "mirroring `transferringSessions`", read "alongside the node's transfer
  claim".

The fence itself remains unbuilt: `ownerGeneration` is the constant 1
([`HydrangeaService.swift:250`](../Sources/NucleicCore/Hydrangea/HydrangeaService.swift)).

The primitive that already solves this exists, but only in the **runner pool**, at host grain:
a monotonic `epoch` stamped at boot ([`pool.ts:72-74`](../cloud/nucleic-runner/src/pool.ts),
`bumpEpoch` `:203-205`); a heartbeat with a stale epoch gets **HTTP 409** (`:377-389`); nucleicd
maps 409 → `.fenced` → `exit(75)` **before it writes** ([`Nucleicd.swift:196-204`](../Sources/nucleicd/Nucleicd.swift),
`:360-378`). §4 generalizes exactly this to **session grain in the Swift core** — the one new
safety primitive the feature requires. *(2026-09-26: those anchors are now `pool.ts:84`,
`bumpEpoch` `:197`, the 409 at `:370-371`, and `Nucleicd.swift:232-234` / `:364`. Under the
SDK direction the session-grain fence belongs in `HydrangeaNode`, not "the Swift core" of the app.)*

### 2.3 Offline detection is edge-triggered, with no grace timer

`PeerClient` concludes "offline" the instant a channel's event stream ends
([`PeerClient.swift:762-768`](../Sources/NucleicCore/Sync/PeerClient.swift)); the only backoff is
the reconnect delay (`:769-773`). There is no level-triggered "dead for N seconds" signal — a
transient blip flips the presence dot gray and back. Resuscitation must add its own debounce, and
should gate on the **authoritative** relay signal: `RelayPresence.hasHost == false` for the host's
room ([`RelayTransport.swift:99`](../Sources/NucleicProtocol/Sync/RelayTransport.swift), the
fail-fast at `:586-587`), which reflects whether the host holds *any* socket in its own room
(`roomID == DeviceIdentity.hostID`, [`RelayAccess.swift:68-69`](../Sources/NucleicCore/Sync/RelayAccess.swift))
rather than one dialer's reachability.

*Update 2026-09-26.* Still edge-triggered. The anchors are now:
- the presence drop: [`PeerClient.swift:1461-1469`](../Sources/NucleicCore/Sync/PeerClient.swift);
- the backoff: `:1470-1474`;
- `RelayPresence.hasHost`: [`RelayTransport.swift:126`](../Sources/NucleicProtocol/Sync/RelayTransport.swift);
- the fail-fast: `:688`;
- the room: `RelayAccess.roomID` ([`RelayAccess.swift:93`](../Sources/NucleicCore/Sync/RelayAccess.swift)).

Each file has a `hydrangea/` twin. [AGENT_EVACUATION.md](AGENT_EVACUATION.md) R8 adds a
`departing` presence field. It is advisory only: it never shortens `T_dead` and never lets a
peer seize a session. Its `strandedSessionIDs` let survivors plan a resuscitation in advance.

---

## 3. Topology

```
        ┌─────────── the dead host (Mac or runner) ──────────┐
        │ nucleicd / NucleicApp — was single-writer of S     │
   ✗────┤   SessionController(S) · TranscriptWriter(S)        │  ← process dies / partitions
        │   worktree(S) on local disk (uncommitted work lost) │
        └────────────────────────────────────────────────────┘
                     │ (before death) streamed over the mesh
                     ▼
   relay room  ── RelayPresence: hasHost=false ──►  authoritative "offline" signal
                     │
   ┌─────────────── surviving mesh members (each already mirrors S) ───────────────┐
   │  Mac A            Mac B            runner R           iPhone (mirror: tail only)│
   │  TranscriptMirrorStore(S) = header + all events verbatim, persisted            │
   │  SessionSummary(S) gossip = model/effort/branch/project/lastSeq                │
   └───────────────────────────────┬───────────────────────────────────────────────┘
                                    │ 1. detect offline (debounced + relay-gated)
                                    │ 2. ELECT one resuscitator (deterministic, single-flight)
                                    ▼
                         ┌── elected resuscitator (Mac B, say) ──┐
                         │ 3. claim: bump session owner epoch     │  ← the fence (§4)
                         │ 4. ensure project (match / createProject clone from origin URL)
                         │ 5. place mirrored transcript on disk    │
                         │ 6. materialize worktree from git remote │  (committed+pushed only, wave 1)
                         │ 7. reconstructController(S) + broadcast │  (reuses AppStore.swift:1568)
                         └───────────────────────┬─────────────────┘
                                                 │ S now live here, epoch = N+1
                     ┌───────────────────────────┘
                     ▼
   original host returns ──► learns epoch advanced (gossip / DB reconcile) ──► self-tombstones,
                             refuses to rebuild S (loadSessions guard) ──► inert. No split-brain.
```

---

## 4. The session owner-generation fence (the one new safety primitive)

**Goal:** make "who owns session S" a monotonic, mesh-visible fact, so a unilateral seizure of a
dead peer's session is safe and a returning original demotes itself before writing.

### 4.1 Model

Every session gains a durable **ownership stamp** `(ownerDeviceID, ownerGeneration)`:

- `ownerGeneration: UInt64` — monotonic, starts at 1 at `createSession` (decision 8: shard heads
  already carry 1, so 0 would rank below them). A **claim** (the only
  writer of this field other than create) sets `ownerDeviceID = self`, `ownerGeneration = max(seen
  generations) + 1`.
- The current writer must hold the **highest generation it has ever observed** for S. Any host
  that observes — via `SessionSummary` gossip (§5) or a DB reconcile on reconnect — a generation
  **greater than its own** for a session it is running **immediately quiesces and self-tombstones
  that session** (`ownerGeneration` mismatch ⇒ "I have been superseded"), the session-grain
  analogue of nucleicd's 409 → `exit(75)`. It does *not* fight for the session; monotonicity makes
  a late writer harmless (the transfer engine's `updatedAt`-newest-wins discipline, generalized).

This is deliberately **not** consensus. It is the runner-pool fence (§2.2) lifted to session
grain: a single scalar that only advances, checked at two moments — before a claim and on every
observation of a higher value.

### 4.2 Anti-split-brain argument (the correctness core)

- **Two hosts try to resuscitate simultaneously.** Both compute `max+1` from the same gossiped
  max, so they *tie* on generation. The tie is broken by `ownerDeviceID` (lexicographically
  lowest hostID wins — deterministic, no coordination), and the loser observes the winner's stamp
  (same generation, different owner, winner's hostID lower) and stands down. Election (§6) makes a
  double-claim rare; the fence makes it *safe* when it happens.
- **The original was only partitioned and returns mid-turn.** On reconnect it receives the
  gossiped `SessionSummary(S)` with `ownerGeneration = N+1 > N`. Before its `SessionController`
  emits another event, the observation handler quiesces it (interrupt the turn, flush transcript)
  and writes the tombstone. Its own `loadSessions` guard (`AppStore.swift:1374-1376`) then keeps it
  inert across any future relaunch. **Window of overlap:** bounded by gossip latency; during it the
  original may emit events that never reach the new owner's canonical stream — acceptable because
  the new owner's transcript is authoritative from `lastSeq` forward and the original's post-death
  events are discarded, not merged (no CRDT, per invariant #1). Documented as a known limit (§8).
- **A resuscitated session's writes never collide with a stale mirror re-serve.** Mirrors are
  read-only; only a controller writes, and only the highest-generation owner has one.

### 4.3 Persistence + reconstruction guard

- **GRDB v25:** `ALTER TABLE session ADD owner_device_id TEXT`, `ADD owner_generation INTEGER NOT
  NULL DEFAULT 0` (mirrors the v23/v24 additive column pattern,
  [`GRDBMetadataStore.swift:203-238`](../Sources/NucleicCore/Persistence/GRDBMetadataStore.swift)).
  Back-fill: existing rows are owned by this device (they *are* the owner today) at generation 1,
  not 0 (decision 8; see the 2026-10-05 update below).
- **Store methods:** `claimSession(id:owner:generation:)` (atomic CAS: write only if
  `generation > current`), `sessionOwnership(id:)`. Sits beside `tombstoneSession` /
  `activateTransferredSession` (`:486-510`).
- **`reconstructController` guard:** extend the existing `movedToDeviceID` skip
  (`AppStore.swift:1374-1376`) so `loadSessions` also refuses to rebuild a session whose persisted
  `ownerDeviceID != self` at a generation this host did not write — the returning-original inert
  path.
- **Reuse the tombstone for demotion:** a superseded host writes `movedToDeviceID = newOwner`
  (exactly the existing "Moved to <Mac>" read-only surface), so the UX for "this session left me"
  is already built — resuscitation just reaches it via the fence instead of a cooperative move.

*Update 2026-09-26.*
- **The migration slot.** "v25" is taken: `v25-subagent-parent` is a different migration, and
  the latest is `v53-hydrangea-pending-retirement`. The columns take the next free slot.
- **The SDK direction.** The store methods become a persistence port that the node defines and
  the host implements. That is how the transfer engine already works:
  `HydrangeaTransferPersistence` has `tombstoneSource` and `activateDestination`
  ([`HydrangeaTransferPersistence.swift:4`](../hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferPersistence.swift)).
  The app keeps the GRDB columns behind that port.
- **Current anchors.** `tombstoneSession` is now `GRDBMetadataStore.swift:1016`, and
  `activateTransferredSession` is `:1055`. The `loadSessions` guard is described in §2.2.

*Update 2026-10-05 (the build).*
- **Migration.** `v54-session-owner-fence` adds `owner_device_id TEXT` and
  `owner_generation INTEGER NOT NULL DEFAULT 1`. Existing rows are generation 1 owned by this
  device, which matches the generation their shard heads already carry.
- **Resolving the owner.** The database does not know its own device ID (it is installed after
  launch loads sessions), so `owner_device_id` never stores it. NULL is an unclaimed row; the
  empty string is "this host, by a fence claim", which overrides a stale "Moved to" column when
  this host takes back a session it once moved away. Any other value is another device. The
  stamp resolves as: explicit owner, then `moved_to_device_id`, then this host.
  `SessionMetadataOwnershipPersistence` binds the local device ID. Tombstoning clears the
  explicit owner so the moved-to device takes over, and a session arriving back clears it; both
  keep the generation. `SessionRow` never names the owner columns, so an ordinary session save
  cannot undo a claim.
- **A claim that supersedes this host tombstones in the same write.** The port requires it, so a
  crash between the claim and the step-down still relaunches with "Moved to <winner>". The
  explicit owner survives a late save from a controller that had not stopped yet; at launch,
  `restoringSupersededTombstones` re-tombstones any row owned elsewhere that lost its moved
  columns, before anything is rebuilt.
- **Transfers advance the generation.** `SessionTransferRecord.ownerGeneration` carries the
  source's generation, and the destination activates at `max(held, carried + 1)`. A pre-fence
  source sends none, and the arrival keeps its row's generation.
- **Ordering.** A stamp is `(generation, ownerDeviceID)`. A higher generation wins; at equal
  generations the lexicographically lower device ID wins (§4.2). The value type and its ordering
  live in `HydrangeaProtocol` (`SessionOwnership`), because both the wire and the node use them.
- **The port.** `HydrangeaSessionOwnershipPersistence` lives in `HydrangeaNode` beside the
  transfer port's pattern. It has `sessionOwnership(id:)` and `claimSession(_:)`. A claim
  writes only if the new stamp outranks the stored one, and returns the stamp that is stored
  afterwards, so a losing claimant learns the winner in the same call.
- **The fence.** `HydrangeaSessionFence` in the node is the decision layer. It turns an observed
  stamp into one of: ignore, record (a newer stamp for a session this host does not run), or
  demote (this host runs the session and has been outranked). The app performs a demotion
  through the existing tombstone, so "Moved to <host>" needs no new UI.

---

## 5. Wire additions (additive, capability-gated — the HYDRANGEA_RUNNER §11.4 recipe)

All changes are additive, decode-defaulted, and gated so old peers bounce cleanly
(`ClientMsg` throws on unknown tags; `HostMsg` falls back to `.unknown`; new struct fields use
`decodeIfPresent`). New payloads land in a new `ResuscitationMessages.swift` beside
`TransferMessages.swift`.

1. **Capabilities** ([`WireMessages.swift`](../Sources/NucleicProtocol/Sync/WireMessages.swift)):
   - `WireClientCapabilities.canResuscitate` — a member that faithfully mirrors and can host
     (Mac/runner; **never** a phone). Advertised in `Hello`/`Welcome`.
   - `WireCapabilities.canBeResuscitated` — a host permits its sessions to be reconstructed
     elsewhere on death (default on for runners **and Macs**, decision 5; a per-project opt-out
     in Settings, §9).
2. **Ownership on the gossip** (`SessionSummary`, additive trailing fields, `:506-510` pattern):
   `ownerDeviceID: String?`, `ownerGeneration: UInt64?` (decode-default `nil`/`0`). This is the
   whole fence's transport — no new verb needed for the *observation* path; it rides the existing
   `sessionUpdated`/`sessionList` broadcasts.

   *Update 2026-10-05.* The two fields travel together or not at all. Their presence is the
   fence-support signal of decision 2: a summary without them came from a pre-fence build, and
   that session is never resuscitable. So a build must not send the stamp unless it also runs
   the demotion path in §4.1; the two ship in the same change. Absent fields encode as omitted,
   so the protocol ABI fixtures do not change.

   *As built (2026-10-06).* One optional field, `SessionSummary.ownership: SessionOwnership?`,
   so owner and generation cannot be sent apart. The owner publishes it only for its own live
   sessions, never on a tombstone, and only once its device ID is known. A receiver accepts a
   stamp only from the device it names: a peer may assert its own ownership, never a third
   device's. Observation runs on every peer-presence fold (`observeSessionOwnership`), skips
   sessions this Mac has no row for and stamps it has already seen, and a `.superseded` verdict
   stops the controller, re-writes the tombstone after shutdown, and surfaces "Moved to" exactly
   as a completed transfer does. A paired device can therefore stop one of this Mac's sessions by
   publishing a higher stamp; that is the same trust pairing already grants transfers.
3. **Clonable origin URL on the descriptor.** `ProjectDescriptor.normalizedRemote`
   ([`TransferMessages.swift:161-189`](../Sources/NucleicProtocol/Sync/TransferMessages.swift)) is a
   *fingerprint* (scheme + creds stripped, `TransferGit.swift:90-106`) — **not clonable**. Add
   `ProjectDescriptor.cloneURL: String?` (a credential-stripped, publishable `origin`) so a
   resuscitator that has never seen
   the project can `createProject` it (`AppStore.swift:9676-9696`). Gossiped in a new lightweight
   `ResuscitableSessionInfo` (below). It remains nil for `localOnly`: a Mac with the exact pinned
   `history` and root `worktreeSnapshot` heads, `canMaterializeProjects`, and the advertised
   decryptable key generation may instead acquire that Project as `.materialized` (or `.held` on
   an exact retry). That self-contained path covers every enrolled full worktree, including forge
   clones; shallow, partial/promisor, and LFS sources remain clone-only. Linux runners materialize
   on the same terms as Macs — there is no build gate
   ([HYDRANGEA_MATERIALIZATION.md](HYDRANGEA_MATERIALIZATION.md)).
   The published `cloneURL` is **credential-free by construction**: URL credentials and the scp
   username are stripped at publication, publication is network-only (password-shaped scp
   authorities, `localhost:/...`, `file://` and bare local paths are never published), and a
   leading `-`, whitespace/control characters and a scheme-position `ext::` prefix are refused
   outright. The **receiver** restores Git's conventional SSH user at the execution boundary via
   `ProjectDescriptor.receiverCloneURL(_:)`: a userless scp form defaults to `git@`, a URL-form
   remote is unchanged, and any refusal is `nil` rather than a best-effort string. A resuscitator
   must therefore clone the *receiver* form, not the gossiped one.
4. **Claim coordination verbs** (for automatic mode; the manual rung needs none of these):
   - `ClientMsg.resuscitationClaim(ResuscitationClaim {sessionID, ownerDeviceID, ownerGeneration,
     roomID})` — broadcast to the mesh at the moment of claim, gated on the *receivers*
     advertising `canResuscitate`. Purely advisory (the fence in §4 is the real guard); it lets
     other candidates stand down *before* wasting a rebuild.
   - `HostMsg.resuscitableSessions([ResuscitableSessionInfo])` — a member's answer to "what sessions
     of host X do you hold a complete mirror of?" (`{sessionID, heldSeq, hasNativeTranscript,
     cloneURL, ownerGeneration}`), so the elector picks the most-complete source and confirms
     coverage before claiming. Answered from `TranscriptMirrorStore.heldSeq`. **Eligibility rests
     on that value being a *contiguous-prefix* watermark rather than a high-water mark** — "I hold
     every event through `heldSeq`, with no gaps" — a semantic now owned by `HydrangeaMirror`
     (HYDRANGEA_SDK_DESIGN §5.5), enforced by the store's `where event.seq == held + 1` run guard;
     an elector that treats it as a maximum will pick a source with holes.
5. **Optional native-memory pull** (bridges toward §7 fidelity without full checkpointing):
   `ClientMsg.fetchNativeTranscript(sessionID)` → chunked reply, so a resuscitator that lacks the
   native `<backendSessionID>.jsonl` can pull it from a *peer that transferred the session earlier*
   if one exists. Absent a holder ⇒ fresh-context fallback (§1 limit 2). Gated on a new
   `canServeNativeTranscript`.

Per the recipe: each new `ClientMsg`/`SyncClient.Event` case must be handled in all four exhaustive
switches — `ConnectionHandler.messageLoop`, `SyncClient.messageLoop`, iOS `RemoteStore` (×2), iOS
`HostConnection` — the iOS ones visible only under `xcodebuild` (HYDRANGEA_RUNNER §11.2). On a phone
every new case is **inert** (a phone neither resuscitates nor is resuscitated).

---

## 6. Detection, election, and the reconstruction sequence

### 6.1 Confirming "truly offline" (`ResuscitationMonitor`, new, in `HydrangeaNode`)

*(Placed in NucleicCore by the 2026-07-13 draft. Moved to the node by the 2026-09-26 owner
direction; see the status note.)*

A host is a **resuscitation candidate target** when, for a debounce window `T_dead` (default 45 s,
Settings-tunable), **both**:

- `PeerClient` presence for that host stays `connected == false` across the whole window (not a
  single blip), **and**
- the relay reports `RelayPresence.hasHost == false` for that host's room (`RelayTransport.swift:99`)
  — the authoritative signal that the host holds no socket anywhere, not just that *this* dialer
  can't reach it.

Gating on the relay signal is what distinguishes "the host died" from "my link to it flapped."
If the relay itself is unreachable to the observer, it **does not resuscitate** (fail-safe: a
network partition on the observer's side must never trigger a seizure) — it waits.

*Update 2026-10-05.* This gate applies to the manual action too (decision 4). "Resuscitate on
this Mac" is offered only once both conditions hold. There is no override.

### 6.2 Election (single-flight, deterministic, no coordinator)

Among mesh members that (a) advertise `canResuscitate`, (b) hold a **complete** mirror of S
(`heldSeq == SessionSummary.lastSeq`), and (c) can reach the relay, the resuscitator is chosen by
a pure function — **lowest `hostID`** by default (deterministic, requires no messages), or the
**user-designated backup host/runner** if one is configured (§9). Once the Hydrangea shard layer
ships, eligibility gains a criterion and the tie-break gains a preference: prefer **replica-set
members holding the newest mesh-durable `worktreeSnapshot` head** for S (HYDRANGEA_SHARDING §9.2),
then lowest `hostID`. The winner claims; others
observe the claim (§5.4) or the bumped generation (§4) and stand down. `resuscitatingSessions:
Set<SessionID>` is the in-memory single-flight guard, mirroring `transferringSessions`
(`AppStore.swift:1181`). Ties/races are *safe* by §4.2, not merely *rare* by election.
*(2026-09-26: `transferringSessions` no longer exists. The guard belongs in the node, beside its
transfer claim (`HydrangeaTransferClaimAuthority`), so a session cannot be both resuscitating and
transferring.)*

### 6.3 Reconstruction (reuses the transfer destination half wholesale)

Once elected and claimed, the resuscitator runs a `SessionResuscitator` (new, NucleicCore) that is
the importer's `stage → activate` pipeline with a **local/remote producer** instead of a network
source. *(2026-09-26: `SessionResuscitator` now belongs in the SDK. `HydrangeaNode` drives it and
reuses `HydrangeaTransfer`'s destination half. Resolving the project and rebuilding the controller
stay app-side, behind the delegate the transfer destination already calls:
`HydrangeaTransferPayloadDelegate`, with `resolveTransferDestinationProject` and
`activateTransferredSession`. Current app anchors:*
- *`resolveTransferProject`: `AppStore.swift:24754`;*
- *`reconstructController`: `:5208`;*
- *`activateTransferredSession`: `:24825` and `:24857`;*
- *`recoverInterruptedTransfers`: `:24717`;*
- *the importer's `stage`: `SessionTransferImporter.swift:474-540`. It places the transcript at
  `:484-490` and rewrites the header at `:521-526`.)*

1. **Claim** — `store.claimSession(id:owner:self:generation:max+1)` (§4.3); add to
   `resuscitatingSessions`.
2. **Ensure the project** — `resolveTransferProject` (`AppStore.swift:9063-9077`) by UUID / root
   commit / normalized remote. If absent and `cloneURL` exists, use `createProject(cloneURL)`
   (§5.3). For any enrolled project with a valid exact-key pin, run the project-materialization
   journal through `.staging`, `.objectsVerified`, `.destinationReserved`, `.renamed`, and
   `.registered`, reproduce the root checkout, then commit `.materialized` tenancy. The resulting
   acquisition is `.materialized`; an exact already-applied pin is `.held`. A terminal absence of
   both paths remains unavailable rather than inventing an origin. A capture-budget refusal has no
   pin and therefore uses only that sanitized clone fallback, cloned through the receiver form
   (§5 item 3), which defaults a userless scp remote to `git@`.
   **This bootstraps a missing *project*; it is not a session move.** It does not replace or alter
   session transfer, it is not a transfer item kind, and it added **no project-materialization
   progress verb** — nothing here reports capture or apply progress on the wire. Once the Project
   exists, reconstruction simply resumes at the next step.
3. **Place the transcript** — copy the local `TranscriptMirrorStore` file to
   `transcriptsDir/<sessionID>/transcript.jsonl` and rewrite its header for the new worktree via
   `TranscriptHeaderRewriter.destinationHeader` (exactly `SessionTransferImporter.swift:358-397`). If
   `heldSeq < lastSeq`, top up the gap from another mirror-holder via `fetchTranscript` first.
4. **Materialize the worktree** — `git fetch origin && git worktree add <path> <branch>` at the last
   durably-recoverable SHA (the pushed branch tip, else `baseSHA`). Wave 1 recovers committed+pushed
   state only (§2.1); once Hydrangea shards are held for S, this step is replaced by the shard
   restore (HYDRANGEA_SHARDING §9.1: apply `history` + `worktreeSnapshot` packs, branch at the
   recorded tip, re-dirty the tree and replay the index — uncommitted and staged edits
   byte-recovered).
   This project bootstrap does not replace or modify session transfer. Once the Project exists,
   reconstruction resumes here, and an already-running session still uses the existing two-phase
   transfer destination path unchanged.
   *(2026-10-05, decision 3: the shard restore is the primary path from the first manual release,
   not a later replacement. Use `HydrangeaRestore.materializeWorktree` when this host holds the
   session's `history` and `worktreeSnapshot` heads; fall back to the git fetch above only when it
   holds neither.)*
5. **Native memory** — if a peer can serve `<backendSessionID>.jsonl` (§5.5) place it and keep the
   id; else drop the id → fresh-context fallback (`SessionTransferImporter.swift:368-390`), agent
   re-primes from the Nucleic transcript.
   *(2026-10-05: the source is the shard `nativeTranscript` stream through
   `HydrangeaRestore.restoreNativeTranscript`, not a peer pull. The resume spike (decision 6)
   proves this path, including a snapshot taken mid-turn, before item 2 ships.)*
6. **Reconstruct + broadcast** — `reconstructController(for:in:events:)` (`AppStore.swift:1568-1588`)
   → register → observe → broadcast `sessionUpdated` with the new `ownerDeviceID`/`ownerGeneration`.
   Stamp `arrivedFrom` (provenance, reusing the v24 columns) so the UI shows "Resuscitated from
   <dead host>".
7. **Clear** single-flight; the session is now live and owned here.

Idempotency & crash-recovery reuse the transfer machinery: a `session_transfer`-style lock row
(direction `.resuscitating`) makes step 6 replayable, and `recoverInterruptedTransfers`
(`AppStore.swift:8982-9011`) is extended to finish or discard a half-done resuscitation on relaunch,
exactly as it does `.tombstoned`/`.ready` today.

---

## 7. Deferred fidelity — **superseded by [HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md)**

> **This section's original design (streaming whole checkpoint bundles, keep-newest-only) is
> superseded.** The §2.1 gap is now closed by the **Hydrangea shard layer**, specified in full in
> HYDRANGEA_SHARDING.md. Rationale for the redesign (HYDRANGEA_SHARDING §9): a bundle per checkpoint
> re-ships the entire snapshot and is opaque — no dedup across checkpoints, no set-difference
> reconciliation, no partial backfill — whereas content-addressed shards of the *incremental
> pack* ship only changed objects, satisfying "no constant git ops, no syncing of entire
> worktrees."

What resuscitation needs to know about the shard layer:

- **Producer (owning host):** `HydrangeaSnapshotter` — on a cadence (default 20 s while dirty) + at
  turn boundaries, a throwaway-index `git write-tree` snapshot capturing **both** the working
  files and the staged index (untracked captured, `.gitignore` respected; the `finalize(.auto)`
  recipe at `WorktreeManager.swift:449-476` generalized so the session branch/index are never
  touched) → thin incremental pack → ≤2 MiB encrypted content-addressed shards + a
  generation-stamped manifest (HYDRANGEA_SHARDING §6).
- **Mirror (replica set):** `HydrangeaShardStore` + `HydrangeaSyncCoordinator`, the
  `TranscriptMirrorStore`/`TranscriptSyncCoordinator` pattern with set-difference reconciliation
  (HYDRANGEA_SHARDING §7–8). Shards go to a deterministic **replica set** (R=2 beyond the owner,
  hybrid rendezvous + pinned always-on members), not to every member.
- **Restore:** §6.3 step 4 is replaced by HYDRANGEA_SHARDING §9.1 — apply the manifest-chain packs,
  branch at the recorded tip, two-tree `read-tree` to re-dirty the worktree, replay the index.
  RPO = one snapshot cadence, published honestly (§8).
- **Fencing composes:** manifests carry `(ownerDeviceID, ownerGeneration)`; a stale-generation
  manifest never advances a head (HYDRANGEA_SHARDING §10), so the shard layer inherits §4's fence
  rather than weakening it.
- The shard layer's `nativeTranscript` stream also supersedes the §5.5 peer-pull as the durable
  path to true `--resume` fidelity.

It remains additive to everything above: a resuscitation with no shards held simply falls back
to committed+pushed state.

---

## 8. Risks / honesty notes

- **Lost uncommitted work is the headline limit (wave 1).** Copy must say plainly: *"Resuscitation
  restores your session's conversation, the agent's memory, and code you had committed and pushed.
  Uncommitted edits at the moment of the crash are re-derived by the agent from its restored
  memory, not byte-recovered"* — until the Hydrangea shard layer ships
  ([HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md)); after it, the honest claim becomes "recovered to
  within one snapshot interval (~20 s)." Never imply a crash is lossless.
- **Single-writer is protected by monotonicity, not consensus.** The correctness rests entirely on
  §4.2. The bounded overlap window (a partitioned original emitting events after the new owner
  claims, before it sees the gossip) is real and its events are *discarded, not merged* — consistent
  with invariant #1, but it means a few seconds of the original's post-death output can be lost.
  This must be a documented, tested property, not an accident.
- **Never resuscitate on the observer's own partition.** If the observer can't reach the relay it
  must **not** seize (it can't tell dead from partitioned). Fail-safe = wait. This is the inverse of
  the runner fence and the easiest thing to get dangerously wrong.
- **Phones are viewers only.** A phone can *see* a session was resuscitated and *trigger* the manual
  action against an eligible Mac/runner, but never be a source or target (§1 limit 1).
- **Credentials must already be on the resuscitator.** A rebuilt session's next turn needs the
  agent credentials; the credential mesh (HYDRANGEA_RUNNER §6) already puts them on every eligible host,
  but a resuscitator lacking a kind must surface the existing `credentialNeeded` path, not fail
  silently.
- **Thundering herd.** N eligible Macs all detecting death at once is bounded by §6.2 election +
  §4.2 fencing; still, the claim broadcast (§5.4) should carry a small deterministic jitter by
  `hostID` so the lowest-hostID host claims first and the rest observe before rebuilding.
- **Automatic mode is opt-in and reversible.** Ship the manual "Resuscitate" action first (§6.3
  steps 2-7, user-initiated); enable automatic failover per-host/per-project in Settings only after
  the fence is proven, because an over-eager auto-seizure is worse than a missed one.
- **Runner interplay.** A runner already self-fences on the pool epoch (`Nucleicd.swift:196`,
  now `:232-234`); the session fence composes with it (a runner that `exit(75)`s has its sessions resuscitated by the
  mesh; a runner that returns finds its sessions superseded and stays inert). Keep the two fences
  independent — host-grain (pool) and session-grain (this doc) — never conflate them.

---

## 9. Settings surface (Settings ▸ Hydrangea ▸ Resuscitation)

- **Master toggle** `nucleic.resuscitation.enabled` (default off in wave 1; the manual action is
  always available when a host is confirmed offline).
- **Automatic failover** `nucleic.resuscitation.auto` + a **designated backup** picker (a host/
  runner from the mesh roster; blank ⇒ lowest-hostID election, §6.2).
- **Dead-debounce** `nucleic.resuscitation.deadSeconds` (default 45, clamp 15…300).
- **Per-host / per-project opt-out** feeding `canBeResuscitated` (§5.1) — some projects (org policy,
  side effects) must never auto-restart elsewhere. Default: rescuable, on Macs and runners alike
  (decision 5).
- Read-only status: which of this host's sessions are eligible (mirror-complete on ≥1 peer), and a
  "Resuscitated from <host>" provenance badge on arrived sessions (reusing the `arrivedFrom` chevron,
  MESH_TRANSFER Phase 5).

---

## 10. Phasing (ordered work queue)

> **Where this stands (2026-09-26).** Items 1–5 are not started. Item 6 is mostly built: the shard
> layer ships every phase except phase 4, and phase 4 waits on items 1–2 here. One more thing
> waits on this list. The lock ledger's successor election after an authority dies
> ([SHARDING §17.3](HYDRANGEA_SHARDING.md#173-the-lock-authority)) reuses §6.2 here, so it is
> unbuilt too. Only the off-roster succession exists. So the next resuscitation work is item 1,
> the fence.
>
> The order relative to [AGENT_EVACUATION.md](AGENT_EVACUATION.md) is **evacuation first**. Its
> phases E1–E4 need nothing from this list. Its E5 shares the native-transcript adoption with
> SHARDING phase 4. Its E7 starts after items 1–4 here and after SHARDING phase 4. The work below
> now belongs in the SDK (`HydrangeaNode`), per the status note. In item 1, "GRDB v25" means the
> next free migration slot, behind a node-defined persistence port (§4.3).
>
> **Drills.** Items 2–4 each ship with their drill scenarios from
> [AGENT_EVACUATION R19](AGENT_EVACUATION.md#r19-drills-rehearsing-emergencies), run on a drill
> mesh where real processes are killed, frozen and partitioned:
> - item 2: `sudden-death`, which gives manual reconstruction a truly dead host to work against;
> - item 3: `asleep-in-bag` (a frozen host, then its return) and `observer-partition` (an
>   observer's own outage must not seize);
> - item 4: all three, run unattended, plus `battery-lies` (an evacuation cut short).
>
> `T_dead` may be shortened only on a drill mesh or for drill sessions, never for a real one.
>
> **Progress (2026-10-06).** Item 1 is built: the `SessionOwnership` stamp, the node's
> `HydrangeaSessionOwnershipPersistence` port and `HydrangeaSessionFence`, the v54 migration and
> GRDB implementation, the launch guard, transfers advancing the generation (§4.3), and the stamp
> on `SessionSummary` with the step-down path (§5 item 2).
>
> The shard-head generation was deferred to item 2 and is now done there (step 3 below).
>
> **Item 2 plan (approved 2026-10-06), in order:** (1) the candidate ledger; (2) a relay
> presence probe; (3) the shard generation threaded through `HydrangeaService` (SHARDING
> phase 4); (4) `SessionResuscitator`; (5) the Mac UI; (6) a loopback reconstruction test and an
> in-process sudden-death test (the real drill mesh is separate work).
> - *Step 1 done.* `HydrangeaResuscitationLedger` (node) keeps every connected peer's stamped,
>   live sessions as candidates; a disconnected peer's candidates are kept, because its live
>   list is cleared exactly when it is needed. A peer may only nominate sessions it owns.
>   Eligibility requires a complete mirror prefix at the owner's revert epoch and a code source
>   (shards or a clone URL), and honours the opt-out. GRDB v55 `resuscitation_candidate` stores
>   it; `AppStore.reconcileResuscitationCandidates` runs on every peer fold.
> - *Step 2 done.* `HydrangeaRelayPresenceProbe` (node) joins the owner's room as a client with
>   the membership token the owner issued this Mac, reads the presence broadcast the relay sends
>   on admission, and leaves: `hostAbsent`, `hostPresent`, or `unreachable` (a failed join, a
>   room that closes early, or no presence within the timeout). Only `hostAbsent` confirms.
>   `AppStore.confirmOwnerGone` also requires that this Mac has no live connection to the owner;
>   a device it holds no relay membership for can never be confirmed gone.
> - *Step 3 done.* `HydrangeaService` no longer stamps the constant 1. `SessionInput` carries
>   the session's fence generation (omitted from its JSON at the baseline, so unchanged sessions
>   encode as before), the app fills it from the store, and capture writes at it. Compaction and
>   stream deletion, which have no `SessionInput`, use the generation of the session's head when
>   this device wrote it. "Sessions this device owns" follows the head's manifest owner at any
>   generation. A resuscitator's fresh chain at generation 2 now takes the head from the dead
>   owner's longer generation-1 chain.
> - *Step 4 done.* `HydrangeaSessionResuscitator` (node) runs §6.3 over existing ports: the
>   transfer persistence and payload delegate, the ownership port, and an environment of thin
>   seams (relay confirmation, the mirror store, `rebuildDurabilitySession`, a pushed-branch git
>   fallback, and `restoreDurabilityNativeTranscript`). It asks the relay twice, before starting
>   and again just before the commit. The project resolves by project ID (a shard-restorable
>   project keeps its UUID across Macs). A native-chain ID that differs from the header's
>   renames the file, so `--resume` opens the right one. `AppStore.resuscitateSession` wires it.
>   **Departure from the plan:** there is no `.resuscitating` lock row. Activation is the single
>   commit point and everything before it is files at paths derived from the session, so a
>   failure discards them at once and a retry after a crash discards leftovers first, both
>   through the transfer discard. A lock state would have changed pinned transfer DTOs, the
>   GRDB column and every exhaustive recovery switch for no added safety.
> - *Step 5 done.* The Hydrangea store viewer has a "Sessions on Macs that went offline"
>   section (`ResuscitationSection`). It groups the candidate ledger by Mac, shows only Macs not
>   connected right now, asks the relay about each Mac when it appears (with "Check Again"), and
>   enables "Resuscitate on This Mac…" only on `hostAbsent` with a complete mirror and the
>   project present. The confirmation says what continues and what is lost. The per-project
>   opt-out (decision 5) and the "Resuscitated from" wording, which this step first left undone
>   (eligibility passed `optedOut: false`; the arrived row read "Arrived from"), shipped on
>   2026-10-08: see "Ship tail" below.
> - *Step 6 done (in-process).* `ResuscitationLoopbackTests` runs two Macs in one process over
>   real parts: Mac A's chat (committed, staged, unstaged and untracked work) is captured into a
>   real shard store; Mac B, a clone holding only `main`, rebuilds it through the resuscitator,
>   the real AppStore destination half and a real transcript mirror. The checkout matches byte
>   for byte, B owns it at generation 2 and publishes that stamp, and A, coming back, steps down
>   to "Moved to" B. The real drill mesh (`sudden-death` with killed processes, AGENT_EVACUATION
>   R19) is still separate work, as is the resume test (decision 6), which gates shipping.
> - *Ship tail (2026-10-08): the opt-out and the wording are done; the resume test and the
>   sudden-death drill remain.*
>   - *Opt-out (decision 5).* `Project.resuscitationOptOut` (default false: rescuable), stored in
>     a new `project.resuscitation_opt_out` column (GRDB v56) and set by the "Let other Macs
>     resuscitate this project's chats" toggle in the project settings sheet. There is no
>     `canBeResuscitated` field on the wire; the marker a peer reads is the ownership stamp on
>     `SessionSummary` (decision 2), so the opt-out is expressed by withholding it:
>     `AppStore.publishedOwnership(for:)` returns nil for a session in an opted-out project, and
>     `setProjectResuscitationOptOut` republishes the project's live sessions at once. A connected
>     peer's ledger then drops the candidate (`reconcile` removes a session whose summary lost its
>     stamp) and no peer offers Resuscitate for it. No wire or twinned type changed. The same
>     setting also makes `resuscitationEligibility` return `.optedOut` for a peer session in a
>     project this Mac opted out, so that Mac won't rebuild it either. **Per host:** the flag
>     lives on each Mac's own project row, so it governs what *this* Mac advertises and rebuilds;
>     it is not synced, and a peer's setting never changes what this Mac publishes. Withdrawing
>     the stamp also withdraws the owner's promise to step down when outranked (decision 2 ties
>     them), which is moot: nobody can claim a session that is not a candidate. Transfers are
>     cooperative and unaffected. A candidate a peer already holds while that peer is
>     disconnected stays until it reconnects, as for any ledger entry.
>   - *"Resuscitated from" wording.* `Session.arrivedByResuscitation` (GRDB v56
>     `session.arrived_by_resuscitation`) is set at activation when the transfer ID carries the
>     resuscitator's `resuscitate-` prefix (`ResuscitationProvenance`, in
>     `AppStore+Resuscitation.swift`; a Mac-local marker, no wire field changed). Aligned: the
>     sidebar arrival tooltip (`RootView`), the activity-feed headline (`ActivityFeedView`; the
>     event keeps kind `transferredIn` and carries `detail: "resuscitated"`, so older builds
>     still render the row as "Arrived from"), the network-activity line ("Resuscitated here")
>     and the transfer diagnostics line the Mesh Viewer lists. The shape matches "Moved to
>     <host>". iOS and peer mirrors keep "Arrived from", since the marker is not on the wire.
>     No separate transcript marker or notification exists for an arrival today, so nothing
>     else needed aligning.
>   - *Still open:* the resume test (decision 6; needs the owner logged in to `claude` on a
>     Mac; a containerised version is covered by the F4 spike) and the `sudden-death` drill on a
>     real drill mesh (the F5 harness).
>
> **Update 2026-10-05.** Item 1 is in progress, in parallel with AGENT_EVACUATION E1–E4
> (decision 1). Item 2 now includes SHARDING phase 4 (decision 3), and the resume spike
> (decision 6) must finish before item 2 ships. Item 5 is dropped: the shard `nativeTranscript`
> stream replaces the peer pull.

1. **The session fence (§4).** GRDB v25 columns + `claimSession`/`sessionOwnership` + the
   `reconstructController`/`loadSessions` supersession guard + `SessionSummary` ownership fields
   (§5.2). Tests first — this is the safety core and must be bullet-proof before anything seizes.
2. **Manual reconstruction (§6.3 steps 2-7) behind the fence.** A user-invoked "Resuscitate on this
   Mac" against a confirmed-offline host, reusing the importer pipeline with the local mirror +
   `cloneURL` producer. Proves the whole data path with a human in the loop. Includes `cloneURL` on
   the descriptor (§5.3) and the resuscitation lock + `recoverInterruptedTransfers` extension (§6.3).
3. **Detection + election (§6.1-6.2).** `ResuscitationMonitor` (relay-gated debounce) + deterministic
   election + the claim/`resuscitableSessions` verbs (§5.4). Still manual-confirm by default.
   *Progress 2026-10-12:* `HydrangeaResuscitationMonitor` is node-owned and uses
   `HydrangeaNodeClock` for its 250 ms polling, **3 s** standby-covered debounce, **45 s**
   no-standby fallback, and stable **0–500 ms** election jitter. These are the general-tier
   parameters to revisit with F4 measurements; relay socket expiry adds its own delay. Every
   detection requires loss of all live owner paths plus relay `hostAbsent`; `hostPresent`, an
   observer outage, a restored path or lost eligibility resets the debounce. Election accepts
   only relay-reachable, project-holding, capable members with complete mirrors: an eligible
   designated backup wins, otherwise newest-durable-snapshot replicas precede lowest host ID.
   Typed observation/member ports provide those facts; states/events expose manual candidates,
   election, reconstruction, success and failure. The node installs/starts/stops the monitor.
   No new wire verbs were added: app adoption must supply authenticated member/coverage evidence
   through the port; the fence remains authoritative when views differ. Current anchors were
   re-derived before implementation: node `Resuscitation/{HydrangeaSessionFence,
   HydrangeaResuscitationLedger,HydrangeaRelayPresenceProbe,HydrangeaSessionResuscitator}.swift`,
   `HydrangeaTransferClaimAuthority`, app `SessionMetadataOwnershipPersistence`,
   `GRDBMetadataStore.activateDestination`, and `AppStore.resuscitateSession` /
   `confirmOwnerGone` / `observeSessionOwnership` replace the historical
   §1–§10 line numbers; the shard/mirror restoration path is the existing resuscitator.
4. **Automatic failover (§9).** Flip election to auto-claim behind the opt-in toggle + designated
   backup; jitter + thundering-herd hardening; the "Resuscitated from <host>" UX (Mac + iOS, the
   latter `xcodebuild`-only).
   *Progress 2026-10-12:* `Configuration.resuscitationPolicy` defaults to manual-only and is
   omitted when default. `automaticProjectIDs` opts projects in independently of the owner's
   rescue permission. Reconstruction ports retain their project-then-session leases; final
   activation takes the node's transfer/capture writer lane and rechecks policy, election,
   connection and relay evidence before committing. `HydrangeaResuscitationActivationPersistence` is a new
   required port: one transaction compares the resolved expected owner ID and generation and
   installs generation+1 plus the destination row, including mirror-only row creation. A lost
   race writes nothing; unowned staged files are discarded while a locally activated winner's
   files are preserved. The app GRDB adapter is a follow-up, and
   automatic installation fails closed without the port. Manual activation stays unchanged.
   Returning originals still self-tombstone through the existing observation fence and discard
   post-claim output (decision 7). The drill runner now uses the production monitor/resuscitator;
   its general-tier reference policy is removed, and (below) so is the sub-second one.
   Step-redo/standby promotion and the default-on question belong to B6. The item 2 live
   native-resume test still gates shipping and is not claimed complete by these in-process drills.
   *Validation 2026-10-13:* Linux scratch build passed; the resuscitation/drill/fence/presence
   filter passed 126 tests, including 13 new monitor tests. `sudden-death`, `asleep-in-bag` and
   `observer-partition` pass safety and liveness with the real monitor. `battery-lies` passes
   safety and reactive promotion; evacuation remains pending. The full SDK run completed 2,160
   tests with two environment failures (the hydrashell pipe premise and an SDK-only snapshot
   missing the app source); both passed isolated reruns after repairing the scratch environment.
   B4 production files have zero purity hits. Darwin `swift build --target NucleicCore -j 2`
   remains blocked by sibling `HydrangeaPluginKit` NIO module resolution; integrated validation
   must close that leg. The Mac VM was suspended.

   **Detection tiers (2026-10-13): the low-latency tier is built in the same monitor.**
   - *Heartbeat.* No new wire frame: the existing payload-free `.ping`/`.pong` is sent every
     100 ms, and only over LAN connections (never relay, tailnet or hole-punched). `SyncClient`
     pairs pongs with pings in order and reports the round trip; `PathHeartbeatSampler` turns
     answers and silences into samples, `PathHeartbeatHub` buffers them for the monitor.
   - *Qualification* (`HydrangeaPathQualifier`, on the node clock). A path qualifies when, over
     a sustained 60 s window, p99 RTT ≤ 5 ms (a lost heartbeat counts as infinite, so loss above
     1% fails it), mean jitter ≤ 1 ms, the heartbeat actually ran (≥ 90% of slots), and both ends'
     presence `powerSource` is `ac` (absent or unknown is not qualified). It is disqualified when
     p99 or jitter passes twice the bar, when either end leaves AC (at once, discarding the
     window), when the path stops being direct, or after a gap in the stream. Requalifying needs a
     full clean window again.
   - *Detection.* An owner is suspect when a path that was qualified at its last answer has gone
     3 heartbeat slots (300 ms) without one. Silence, not counted misses, so a connection that
     died with the crashed peer raises it too; one or two lost heartbeats never do. The winner of
     the usual deterministic election then reconstructs at once: no relay probe, standby
     debounce or jitter, and an open relay connection does not veto (the relay keeps a dead
     socket for its ping timeout). Final validation re-checks the heartbeat instead of the relay.
     The fence settles a false positive (decision 7). Any other path takes the general tier.
   - *Timing, drill virtual time.* Crash at 5.0 s, promotion at 5.3 s (detection 300 ms, handoff
     300 ms, reconstruction 0 in-process). The monitor records `HydrangeaResuscitationHandoff` per
     session (tier, last sign of the owner, detection, promotion) as the handoff figure; first
     output from the new owner is a separate, later number (platform plan B6).
   - *Thresholds are defaults, not measurements.* `HydrangeaNode.Configuration.subSecondDetection`
     (omitted when default) carries them until the owner's F4 LAN runs give real distributions.
   - *Drills.* `lan-blip-false-positive` (200 ms partition, two lost heartbeats: no takeover) and
     `sub-second-path-takeover` pass with the real monitor; the node runner declares
     `subSecondDetection` and starts each such drill with a full healthy window behind it. An
     over-eager detector (`missTolerance` 1) fails `noTakeover` and `exactlyOneOwner`, and the fence
     makes the original step down.
   - *Live in production (2026-10-13, wave 7).* The client runtime calls
     `PeerClient.setPathHeartbeat` when it builds its `PeerClient` (interval from
     `subSecondDetection.heartbeatMilliseconds`, LAN connections only), and
     `installResuscitationMonitor` defaults its sample source to the node's own, a
     `HydrangeaMeshPathSampleSource` over the committed transport manager's hub and the two ends'
     presence `powerSource`. A card without `powerSource` yields nil, so such a path never
     qualifies. The app activation port and the native-resume ship gate are unchanged.
   - *Validation 2026-10-13:* Linux scratch build passed; the resuscitation/drill/transport/ABI
     filter passed 158 tests; the full SDK suite passed 2,209 tests. The Darwin `NucleicCore`
     build could not run: the host's macOS VM limit was reached.
   - *App activation port and the per-project toggle (2026-10-13).* `GRDBMetadataStore`
     implements `HydrangeaResuscitationActivationPersistence` (`GRDBMetadataStore+Resuscitation.swift`)
     in one writer transaction over `owner_device_id` / `owner_generation` (v54; no new column): it
     compares the resolved stamp with `expectedOwner`, and only on equality writes the arrival
     through the transfer path's own `writeArrivedSession`, clears the "Moved to" columns and
     stores `claimingOwner.generation`. A different owner or generation, a replay and a row this
     Mac already runs return `false` with no writes; a claim that is not exactly `expected + 1`
     (including overflow) throws `ResuscitationActivationError.invalidClaim`; no local row creates
     one at `claimingOwner`. The app installs the node's monitor with that port the first time a
     project opts in (`AppStore.applyHydrangeaAutomaticFailover`, from the identity-resolved event and
     the toggle), so with no opt-in no monitor runs. The toggle is "Automatic failover" in the
     project settings sheet beside the resuscitation opt-out; it edits
     `resuscitationPolicy.automaticProjectIDs`, persisted per Mac in `UserDefaults`
     (`nucleic.resuscitation.automaticProjectIDs`), default off. The election's only member is
     this Mac, judged on what it can verify itself (mirror, project, relay), since peers do not yet
     advertise mirror coverage: with three or more Macs, two survivors can both rebuild a session
     and the fence settles it, the lower device ID keeping it. Peer evidence arrives with B6.
5. **Native-memory pull (§5.5)** — lift the fresh-context fallback to true `--resume` where a peer
   can serve the native transcript. (Interim rung only — the Hydrangea `nativeTranscript` stream
   makes this durable rather than peer-luck; skip straight to 6 if sequencing allows.)
6. **The Hydrangea shard layer** ([HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md), its own phased queue) —
   the uncommitted-work fidelity upgrade; the largest, last, and fully additive. Its phase 4 is
   the integration point back into §6.3 step 4 and the §6.2 election preference.
   *(2026-09-26: built ahead of items 1–5, except for phase 4. So item 5 can be skipped: the
   `nativeTranscript` stream and `HydrangeaRestore.restoreNativeTranscript` already provide the
   native memory, once phase 4 calls them.)*

---

## 11. Handoff — the seams to build against

Everything the four-lane reconnaissance surfaced, so the next agent starts from map, not search.

> **Current anchors (re-verified 2026-09-26).** The lists below this box are from 2026-07 and
> many line numbers have moved. Use these first. Paths are app-side unless they start with
> `hydrangea/`. Most transfer, mirror, mesh and protocol files also have a `hydrangea/` twin; look
> the symbol up there rather than assuming the same line.
>
> | What | Where now |
> |---|---|
> | Fence placeholder | `ownerGeneration = 1`, [`HydrangeaService.swift:250`](../Sources/NucleicCore/Hydrangea/HydrangeaService.swift) |
> | Tombstone field; `loadSessions` guards | [`Session.swift:165`](../Sources/NucleicCore/Session.swift); [`AppStore.swift:4246`](../Sources/NucleicCore/AppStore.swift) (`:4258`, `:4282`) |
> | Transfer claim (replaced `transferringSessions`) | [`HydrangeaTransferClaimAuthority.swift`](../hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferClaimAuthority.swift); app view `sessionIsTransferClaimed`, `AppStore.swift:2621` |
> | Destination half | `resolveTransferProject` `AppStore.swift:24754`; `activateTransferredSession` `:24825` / `:24857`; `reconstructController` `:5208`; `recoverInterruptedTransfers` `:24717`; `transcriptEvents` (mirror fallback) `:25431` |
> | Importer staging; fresh-context fallback | `stage`, [`SessionTransferImporter.swift:474-540`](../Sources/NucleicCore/Transfer/SessionTransferImporter.swift); `effectiveBackendSessionID` `:519` |
> | Host-implemented ports | [`HydrangeaTransferPersistence.swift:4`](../hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferPersistence.swift); `HydrangeaTransferPayloadDelegate` ([file](../hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferPayloadDelegate.swift)) |
> | GRDB store | `tombstoneSession` [`GRDBMetadataStore.swift:1016`](../Sources/NucleicCore/Persistence/GRDBMetadataStore.swift), `activateTransferredSession` `:1055`; latest migration `v53-hydrangea-pending-retirement` |
> | Shard restore | [`HydrangeaRestore.swift`](../Sources/NucleicCore/Hydrangea/HydrangeaRestore.swift); native memory `restoreNativeTranscript` `:347` |
> | Runner fence | [`pool.ts:84`](../cloud/nucleic-runner/src/pool.ts), `bumpEpoch` `:197`, 409 `:370-371`; [`Nucleicd.swift:232-234`](../Sources/nucleicd/Nucleicd.swift) (`exit(75)`), `:364` (409 → `.fenced`); SIGTERM `:256-273` |
> | Offline signal | [`PeerClient.swift:1461-1474`](../Sources/NucleicCore/Sync/PeerClient.swift); [`RelayTransport.swift:126`](../Sources/NucleicProtocol/Sync/RelayTransport.swift) (`hasHost`), `:688`; [`RelayAccess.swift:93`](../Sources/NucleicCore/Sync/RelayAccess.swift) (`roomID`) |
>
> For the node-side seams resuscitation shares with Evacuation (presence, the rebalance sweep,
> node settings), see [AGENT_EVACUATION §8](AGENT_EVACUATION.md#8-handoff-anchors).

**Reuse verbatim (destination half of transfer):**
- Importer pipeline & staging — [`SessionTransferImporter.swift`](../Sources/NucleicCore/Transfer/SessionTransferImporter.swift):
  `receiveOffer` `:61-124`, `stage` (transcript place `:358-366`, native `:368-390`, header rewrite
  `:392-397`, `staged-session.json` `:408-413`), `recoverableInboundTransfers` `:282-304`,
  `activateRecoveredTransfer` `:311-327`.
- `createFromTransfer` (verify → fetch bundle → worktree add) —
  [`WorktreeManager.swift:834-865`](../Sources/NucleicCore/Git/WorktreeManager.swift).
- `activateTransferredSession` / `reconstructController` (row → runnable controller) —
  [`AppStore.swift`](../Sources/NucleicCore/AppStore.swift) `:9082-9089`, `:1568-1588` (transcript
  mandatory `:1571-1574`; worktree needs path+branch+baseSHA `:1577-1581`).
- Persistence pattern — GRDB v23/v24 additive columns + `session_transfer` lock
  ([`GRDBMetadataStore.swift:203-238`](../Sources/NucleicCore/Persistence/GRDBMetadataStore.swift)),
  `SessionTransferLock` states, `tombstoneSession` `:486-497`, `activateTransferredSession` `:499-510`.

**Read as substrate (mirror + gossip + native path):**
- [`TranscriptMirrorStore.swift`](../Sources/NucleicCore/Mirror/TranscriptMirrorStore.swift) (`heldSeq`
  `:43`, contiguous-prefix run guard `:106`, `writeFull` `:72`, path `:175-179`), [`TranscriptSyncCoordinator.swift`](../Sources/NucleicCore/Mirror/TranscriptSyncCoordinator.swift)
  (reconcile `sync` `:87-136`), wired `AppStore.swift:17010`. Convergent package twins:
  `hydrangea/Sources/HydrangeaMirror/` (same line numbers). Under `.replicationProducer` the
  coordinator is node-owned (`HydrangeaMirrorPolicy`); the **store** stays app-owned and
  node-borrowed on every route, so resuscitation reads the same file set regardless.
- `SessionHeader.backendSessionID`/`worktree`/`model` —
  [`SessionHeader.swift:17-20`](../Sources/NucleicCore/Transcript/SessionHeader.swift).
- `SessionSummary` `:444-510`, `fetchTranscript` verbs
  [`TranscriptSyncMessages.swift`](../Sources/NucleicProtocol/Sync/TranscriptSyncMessages.swift)
  `:27/:52/:77-81`, native resume path
  [`TransferChannel.swift:116-132`](../Sources/NucleicCore/Transfer/TransferChannel.swift),
  `ClaudeCodeBackend.resume` [`:452-453`](../Sources/NucleicCore/Claude/ClaudeCodeBackend.swift).

**Model to generalize (host-grain fence → session-grain):**
- Runner epoch — [`pool.ts:72-74/203-205/377-389`](../cloud/nucleic-runner/src/pool.ts); nucleicd
  honor path [`Nucleicd.swift:185-204/360-378`](../Sources/nucleicd/Nucleicd.swift) (409 → `exit(75)`).

**Trigger inputs:**
- Presence — [`PeerClient.swift`](../Sources/NucleicCore/Sync/PeerClient.swift) presence `:221`,
  drop `:762-768`, backoff `:769-773`; `AppStore` `peerPresenceTask` `:8262-8268`, `meshPeers`
  `:1064`. Relay — [`RelayTransport.swift:99/586-587`](../Sources/NucleicProtocol/Sync/RelayTransport.swift),
  [`RelayListener.swift:112-156`](../Sources/NucleicCore/Sync/RelayListener.swift), room = hostID
  [`RelayAccess.swift:68-69`](../Sources/NucleicCore/Sync/RelayAccess.swift).

**Trip-wires (learned from transfer's own hardening, MESH_TRANSFER Phase 5):**
- `ClientMsg` decode **throws** on unknown tags — gate every new client→host verb on an advertised
  `WireCapabilities` flag, or old hosts disconnect (HYDRANGEA_RUNNER §11.2).
- A new `ClientMsg`/`SyncClient.Event` case breaks **four** exhaustive switches incl. two iOS ones
  the `swift build` won't catch — build iOS with `xcodebuild` (HYDRANGEA_RUNNER §11.1).
- The "never runs in two places" gap the transfer review found (`transferringSessions`, tombstone
  hides from `sessionSummaries`/`snapshot`, refuses `sendInput`) is *exactly* the property the fence
  must give resuscitation — port that discipline, don't reinvent it (MESH_TRANSFER Phase 5 hardening).
  *(2026-09-26: `transferringSessions` is now the node-mediated `HydrangeaTransferClaimAuthority`;
  see the anchors box above.)*
- `resolveTransferProject`'s UUID fast-path must not match an archived project; the importer validates
  `transferID`/`sessionID`/branch as safe path components before building any filesystem path
  (path-traversal fix, MESH_TRANSFER Phase 5) — reuse both guards.

## 12. Tests (required deliverables, per house discipline)

- **Fence unit tests:** `claimSession` CAS monotonicity; two-host simultaneous claim resolves to the
  lowest hostID; a returning-original observation of a higher generation quiesces + tombstones +
  refuses relaunch; `loadSessions` never rebuilds a superseded session. This is the correctness
  proof for §4.2 and must exist before step 2 lands. Also: a session whose owner never sent the
  stamp is not resuscitable (decision 2), and a host that does not run a session records a newer
  stamp without demoting anything.
- **Reconstruction path** over a real GRDB + real temp git repos + real `TranscriptMirrorStore` (the
  loopback style of `SessionTransferTests`): mirror-complete session → reconstruct → runnable
  controller, byte-faithful transcript, fresh-context fallback when no native transcript, and
  `createProject`-clone when the project is absent.
- **Detection/election:** relay-gated debounce (blip does not trigger; sustained offline + `!hasHost`
  does; observer-side relay outage does **not** seize); deterministic election single-flight.
- **Crash recovery:** a half-done resuscitation is finished-or-discarded by
  `recoverInterruptedTransfers` on relaunch, never double-running S.
- **Cross-platform:** protocol + core suites green on **Linux** (the runner is a first-class
  resuscitator/target) and Darwin; iOS builds under `xcodebuild` with every new case inert.
- **Drills** ([AGENT_EVACUATION R19](AGENT_EVACUATION.md#r19-drills-rehearsing-emergencies)):
  `sudden-death`, `asleep-in-bag`, `observer-partition` and `battery-lies` on a drill mesh, with
  real processes killed, frozen and partitioned. Throughout each run, every session has exactly one
  owner, and an observer's own outage seizes nothing. Every timer here (`T_dead`, the debounce,
  election jitter) reads the node's injected clock, so the same scenarios also run on virtual time
  in `make test`.

## 13. Dying gasp (surveyed 2026-10-21, not built)

A dying gasp is a last presence message that a host sends as it goes down (sleep, shutdown or power
loss), so peers can act before normal offline detection finishes. This section records a survey.
Nothing in the tree sends or reads a dying gasp today.

**What exists today.**
- Power facts on `RunnerPresence` (`hydrangea/Sources/HydrangeaProtocol/Sync/MeshCastChannels.swift`)
  are debounced, so a host that is losing power reports late.
- `departing` (R8, [AGENT_EVACUATION](AGENT_EVACUATION.md)) is advisory. It refuses inbound transfer
  offers and lets survivors plan ahead through `strandedSessionIDs`. It is not a failover trigger: it
  never shortens `T_dead` and never starts a resuscitation.
- The drills' detection times differ by about 3 s (3.3 s against 0.3 s). That gap comes from how long
  the relay keeps a dead host's socket open, not from a power signal. The drills give no evidence that
  a host can announce its own death.
- The second-path confirmation in `hydrangea/Sources/HydrangeaNode/Resuscitation/HydrangeaResuscitationMonitor.swift`
  is the check a gasp would bypass (§6.1).

**Proposal (not decided).**
- An optional `dyingGasp` envelope on `RunnerPresence`, behind a capability gated as in §5, with a
  reason field.
- The envelope carries the sender's owner generation, an expiry, and its last known cursors, so a
  receiver can fence without a round trip.
- Urgent fire-and-forget fan-out with a 200 ms budget. The sender does not wait for acknowledgements,
  and a lost gasp costs only the speed-up.
- A standby skips the second-path confirmation for a valid gasp from the session's current owner.
- Lease peers ([HYDRANGEA_LEASES_C5_PLAN.md](../hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md)) fence the
  departing host's leases on receipt, so a borrower stops writing.
- Advisory only. A gasp never confers ownership: takeover still needs the owner-generation CAS (§4)
  and the usual election (§6.2).
- Triggers per platform: macOS sleep and power-off notifications; on Linux, SIGTERM, or logind's
  prepare-for-shutdown and prepare-for-sleep signals; Windows session-end and suspend messages.

**Owner decisions pending.**
1. Default-on sending, or opt-in per host.
2. The trigger set: which events send a gasp.
3. The battery threshold for a low-battery gasp.
4. Linux: SIGTERM only, or logind's signals as well.
