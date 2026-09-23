# Nucleic — Runtime & Persistence Architecture (v0)

Where the contracts meet. [BACKEND_PROTOCOL](BACKEND_PROTOCOL.md) defines the event/approval
model, [SYNC_PROTOCOL](SYNC_PROTOCOL.md) projects it to the phone, [WORKTREE_MANAGER](WORKTREE_MANAGER.md)
owns the git side. This doc defines the **object graph, the single-writer event pipeline, the
persistence schema, and the concurrency model** that wire them together on the Mac host.

**Status:** shipped; doc updated 2026-08-07. Swift 6 strict concurrency.

---

## 1. Object graph

```
                         ┌──────────────── AppStore (@MainActor, @Observable) ───────────────┐
                         │  projects, session list, selection, settings                       │
                         └───────┬───────────────────────────────────────────────┬───────────┘
                                 │ owns N                                          │ owns 1 each
                                 ▼                                                 ▼
                   ┌──────── SessionController (actor) ────────┐         WorktreeManager (actor)
   one per live    │  the hub for ONE session:                 │         ProcessHost (actor)
   session         │   • AgentBackend (adapter + child proc)   │         SyncHost (actor)
                   │   • Worktree handle                       │         PushRelayClient (actor)
                   │   • TranscriptWriter (assigns canon seq)  │         Database (GRDB pool)
                   │   • ApprovalCoordinator                   │
                   │   • derived Session status                │
                   │   • fan-out to subscribers ──────────────┼──▶ UI (MainActor view models)
                   └───────────────────────────────────────────┘  └▶ SyncHost ─▶ iPhone clients
```

The **SessionController is the only writer** of a session's state. Everyone else (UI,
SyncHost, DB) *subscribes*. This single-writer rule is what makes ordering, persistence, and
multi-client sync consistent without locks scattered everywhere.

---

## 2. The event pipeline (single writer, fan-out readers)

```
AgentBackend.start() ──AsyncThrowingStream<AgentEvent>──▶ SessionController.ingest(event)
                                                                │
   (also injected: setup-script logs, approvalResolved echoes, lifecycle markers)
                                                                ▼
                                          1. TranscriptWriter.append → assign CANONICAL seq
                                          2. update derived Session.status (state machine)
                                          3. persist metadata delta to GRDB (status, lastSeq, diffstat)
                                          4. yield to in-process subscribers (UI)
                                          5. SyncHost.broadcast(event, perSubscriberVerbosity)
                                          6. if status ∈ {awaitingApproval, awaitingInput}
                                                 → PushRelayClient → APNs (SYNC §6)
```

### 2.1 Canonical `seq` (reconciles BACKEND_PROTOCOL §3)

The backend adapter stamps a *provisional* per-adapter `seq` for its own stream. But a session
also emits **synthetic** events the adapter never saw — setup-script output, `approvalResolved`
echoes, `interrupted` markers. So the **canonical, session-wide `seq` is (re)assigned by
`TranscriptWriter` at append time**, the single serialization point. That canonical `seq` is
what the transcript stores, the UI renders, and the sync cursor uses. (Amends BACKEND_PROTOCOL
§3.1: the adapter's `seq` is an ordering hint within its own stream; the authority is the
writer.)

### 2.2 Backpressure

`ingest` is an actor-serialized async call; the backend stream is consumed in a single task.
If a slow consumer (a phone on cellular) can't keep up, that's absorbed in `SyncHost`'s
per-subscriber buffering + verbosity coalescing (SYNC_PROTOCOL §5.5) — never by blocking the
writer. The transcript and UI always get the full firehose.

---

## 3. Key actors

| Actor / type | Isolation | Responsibility |
| --- | --- | --- |
| `AppStore` | `@MainActor`, `@Observable` | Top-level UI state: projects, session summaries, selection, settings. Spawns/owns `SessionController`s. |
| `SessionController` | `actor` (one per session) | Orchestrates a session end-to-end; the only writer of its state; fan-out hub. |
| `TranscriptWriter` | `actor` (one per session) | Append-only JSONL, assigns canonical `seq`, fsync policy. |
| `TranscriptReader` | value/service | Reads JSONL for resume + history paging (by `seq` offset). |
| `ApprovalCoordinator` | `actor` (one per session) | Holds outstanding `ApprovalRequest`s; bridges the backend's blocked approval waiter (Claude MCP call / Codex JSON-RPC request) to UI+sync; enforces first-responder-wins. |
| `GitWorktreeManager` | `actor` (conforms to `WorktreeManaging`) | Git/worktree ops; per-repo structural lock (WORKTREE_MANAGER §1). |
| `MergeQueue` | `actor` | Autoship: serializes finished sessions' merges per target branch; FIFO + per-session dedupe; reports status (§3.1). |
| `ProcessHost` | `actor` | Spawns/monitors child processes, line-buffered stdio, signal delivery, lifecycle. |
| `ContainerManager` | `actor` | Sandbox lifecycle *policy*: per-container busy ref-counts, idle timers, teardown, shared-control-container naming, and disk reclamation — `reconcile(activeSessions:)` at launch plus `reclaimIdleClones` on `AppStore`'s 60 s maintenance loop, which also collects an agent's throwaway `linux_container` boxes on their own shorter clock. Drives `ContainerEngine`. |
| `ContainerEngine` | `actor` | In-process container runtime on Apple's `containerization` framework (the mechanism `ContainerManager` drives): one shared VM manager (bundled kernel + vminitd), image store, `vmnet` network, and a registry of live `LinuxContainer`s. Daemonless → VMs are bounded by the app process; `reconcile` is on-disk GC. An agent run is an `exec` whose vsock stdio is adapted to `ProcessHandle` (`ContainerizedProcessHandle`), so backends drive it exactly like a host spawn. |
| `SyncHost` | `actor` (`Sync/SyncHost.swift`) | `SecureChannel`s to clients, subscription registry, per-subscriber broadcast/throttle. |
| `PushRelayClient` | `actor` (`Sync/PushRelayClient.swift`) | Out-of-band notification of a backgrounded phone: posts APNs alert / Live Activity payloads through the edge worker (SYNC_PROTOCOL §6). There is no host-local notification service — the Mac's own attention-getting is the app UI. |
| `Database` | GRDB `DatabasePool` | WAL-mode SQLite; metadata only (transcripts live in JSONL). |

UI never touches an `AgentBackend` or `git` directly — it sends intents to the
`SessionController` (`sendInput`, `respondToApproval`, `requestIntegrate`) and observes state.

### 3.1 Autoship & the merge queue

Autoship (the **Ship** toggle, beside **Auto**) lets a session merge its own branch into
the project's default branch the moment its work is done — no human babysitting the merge.

- **Trigger (disposition-gated).** When a turn's disposition settles `.completed`, an autoship
  session enqueues a `ShipRequest` onto the `MergeQueue` (`AppStore.shipIfCompleted`, the same
  signal that frees a finished session's sandbox). Two callers reach it, because they are the
  same declaration that the work is finished: the model's own classification
  (`AppStore.classifyDisposition`), and the user's **Mark Done** from the sidebar or the phone
  (`AppStore.markSessionDone`, reached over the wire by `ClientMsg.markSessionDone` →
  `markSessionDoneRemote`) — the manual override for a chat the classifier left stuck on
  "Awaiting Input". It never fires mid-turn or while the agent is still asking a question:
  `shipIfCompleted` re-reads the live session and bails unless it is idle at `.awaitingInput`
  with `.completed` as its last disposition, so a Mark Done that `setDisposition` rejected
  (a running, blocked, or terminal chat) can't enqueue a phantom merge.
- **Implies Auto.** Shipping requires an autonomous run, so enabling Ship enables Auto;
  disabling Auto disables Ship (`SessionController.setAutoShip` / `setAuto`).
- **Per-target serialization.** `MergeQueue` processes requests FIFO, strictly one-at-a-time
  per `(projectID, target)` key (different repos/branches still run in parallel). Combined with
  `WorktreeManager`'s per-repo lock this means two sessions never merge into the same branch
  concurrently. A re-fired `.completed` can't double-ship: the queue dedupes per session.
- **Merge against the live tip, never force.** Each request runs `SessionController.integrate`
  (squash), which checks out the *current* target tip and merges — so a session branched from
  an older tip is merged into the post-other-merges branch, never overwriting newer work. A
  conflict is **aborted** (squash resets hard to `HEAD`, since `--squash` sets no `MERGE_HEAD`)
  and returned as `.conflicted([paths])` with the branch intact and the target tree clean.
- **Conflict → stop, don't loop.** On `.conflicted`/`.failed` the queue's status observer turns
  the session's Ship flag off and surfaces an error banner; a human (or a fresh agent turn)
  resolves it. No blind retries.
- **Visibility.** Status (`queued`/`merging`/`merged`/`conflicted`/`failed`) is fanned out on
  `MergeQueue.updates()`, mirrored into `AppStore.shipStatuses` and shown as a header pill.

---

## 4. Persistence schema (GRDB / SQLite, WAL)

Metadata + indices in SQLite; **event bodies stay in transcript JSONL** (BACKEND_PROTOCOL §6).
SQLite stores what must be *queried* (lists, status, resume pointers, queues, caches).

The schema is **defined by code, not by this doc**: `Sources/NucleicCore/Persistence/GRDBMetadataStore.swift`
holds a `DatabaseMigrator` whose migrations run `v1` → `v40-orchestra-batches`. Read that file
for exact columns; each `CREATE TABLE` carries a comment explaining why the table exists. The
ten tables it creates:

| Table | Migration | What it holds |
| --- | --- | --- |
| `project` | v1 | Registered repos: root path, default branch/backend, worktree base, setup script + policy. `default_backend` (and `session.backend`) store a raw `BackendID`, which is now nine cases — `claudeCode`, `codex`, `codexExec`, `grok`, `opencode`, `hermes`, `cursorAgent`, `openclaw`, `acp` (`NucleicProtocol/CoreIdentifiers.swift`). |
| `session` | v1 | One agent run: backend + native resume id, status, worktree/branch/base SHA, model, `last_seq`, transcript paths, diffstat. Most later migrations are `ALTER TABLE session` columns (effort, flags, summary, autoship, nvrsion, keywords, revert epoch, PR link, orchestra sequence/batch…). |
| `approval` | v1 | The live approval queue (resolved history lives in the transcript). |
| `todo` | v5 | Cross-project to-dos, with triage state. |
| `session_activity` | v21 | Derived per-session rollup (message count + per-day histogram) so the dashboard renders from a query. Pure cache. |
| `session_transfer` | v23 | The in-flight mesh-transfer lock — one row per active transfer, reconciled on relaunch. |
| `cast_event` | v27 | Mesh casts published here and mirrored from peers; the primary key *is* the mesh-wide cast identity. |
| `mesh_dispatch` | v28 | Durable queue of chats parked for a mesh runner that wasn't free yet. |
| `tool_summary` | v34 | Cached on-device-model tool-call summary lines, keyed by `tool_call_id`. Pure cache. |
| `hydrashell_event` | v35 | hash build/run telemetry events (retention-swept, `AUTOINCREMENT` id). |

Two things this doc once listed as tables are **not** in SQLite:

- **"Always allow" rules** are per-session and in-memory only — `alwaysRules` on
  `ApprovalCoordinator` (`ApprovalCoordinator.swift:38`). They die with the session by design.
- **Paired devices** live in a JSON file, not a `device` table — `Sync/FilePairedDeviceStore.swift`.
  (Its header explains why the store had to become durable: an in-memory store forgot every pin
  across a host relaunch and rejected the phone's next reconnect.)

Private keys live in **Keychain / Secure Enclave**, never in SQLite. Transcript files live
under `Application Support/Nucleic/sessions/<id>/transcript.jsonl`.

---

## 5. Approval bridging (the tricky bit)

Every backend blocks a waiter when a tool is gated; the `ApprovalCoordinator` is the one seam
they all await, whatever their native trigger (BACKEND_PROTOCOL §7):

```
Claude:  MCP `approve` tool invoked ─┐
Codex:   JSON-RPC requestApproval ───┤
Grok:    HTTP PreToolUse hook ───────┤
ACP:     session/request_permission ─┤
                                     ▼
              ApprovalCoordinator.await(request) -> Decision   (suspends)
                       │ emits AgentEvent.approvalRequested (into the pipeline §2)
                       │ persists row in `approval`
                       ▼
        UI and/or iPhone resolve ──▶ ApprovalCoordinator.resolve(id, decision, by:)
                       │ first responder wins; others get .alreadyResolved
                       ▼
              continuation resumes ─▶ adapter maps Decision → native reply (BACKEND_PROTOCOL §4.1)
                       └ emits approvalResolved into the pipeline (echo, dismiss everywhere)
```

The coordinator's in-memory always-rules are consulted *before* surfacing: a matching rule auto-resolves without ever
emitting `approvalRequested` to humans (matching the normalized "always allow" semantics even
where the CLI re-asks every time).

---

## 5.1 Worker turn boundaries vs. monitor mode

A spawned Orchestra worker runs **one turn**, and its supervisor's `nucleic_worker` /
`nucleic_supervise` call is parked on that turn's end. `nucleic_monitor` breaks the equivalence
between "turn ended" and "worker reported": a worker that arms a watch ends its turn *in order to*
be re-invoked when the watch fires, so the answer it was asked for lands in a later turn.

The signal is already carried end-to-end — the backend sets `RunFinished.waitingOnBackground` from
its armed-monitor set, which becomes `TurnDisposition.waitingBackground` on the session. Worker
plumbing reads it in three places so no surface can call such a worker done:

1. **The join.** `SessionController.joinSettled(onBackgroundWait:)` — used by all three worker
   runners in place of `join()` — loops while the turn it just observed ended with a watch armed,
   waiting for the next turn end instead of returning. Only a turn that ends with nothing armed
   settles it. Three edges release the loop rather than park forever: `stopBackgroundWatches()` (the
   user pressed stop, so no turn is coming), `cancelWorkerRun()` (the supervisor's own run ended,
   which also tears the watches down), and a terminal worker Error state (a backend may emit the
   fatal error without ever following it with `runFinished`).
2. **The supervisor's view.** `OrchestraWorkerCoordinator` carries a third worker state,
   `monitoring`, between `running` and `done`. It counts as outstanding everywhere `running` does —
   `runningCount()`, `isBatchComplete`, sequence advancement — and `nucleic_supervise` additionally
   reports `remaining_monitoring` with a note, so a supervisor is told *why* nothing is landing
   rather than inferring silence. `AppStore.orchestraWorkerChannels` (worker-keyed) lets the monitor
   event sink clear the flag the moment a watch fires and the worker goes back to work.
3. **The UI.** `WorkerRunState.monitoring` (from `.awaitingInput`/`.finished` +
   `.waitingBackground`) reads "Monitoring", keeps the orchestra gold, and is **not** `isSettled` —
   so the Workers panel, the transcript's plan card, and the composer's working bar all keep the
   worker in flight.

The failure this replaces: a worker parked on a watch was `.awaitingInput`, which the worker
vocabulary mapped straight to Done. The supervisor was told the work had landed before it had, and
a sequence started its next step on a report that did not exist.

A *bounded* watch cannot strand a worker: when it exits, stalls, or is shut down it delivers a
closing notice through the sink, which is a turn that ends with nothing armed. Only
`persistent: true` parks indefinitely, which is what it is for.

### 5.2 Worker lifecycle publication into the unified projection

The monitoring semantics above are unchanged. What changes is their publication boundary. After
the owner commits any worker transition, it emits one `SessionSummary` update with the worker
lineage fields `workerParentSessionID`/`workerRootSessionID` — spawn ancestry, distinct from the
worktree/lock `dependencyParentSessionID` (`Sources/NucleicCore/Session.swift:70–87`) — plus true
creation time, current status/disposition and the Nucleic session facet;
local loopback and peer delivery reduce that DTO through the same `HydrangeaProjectionStore` and
`NucleicProjection` fold (HYDRANGEA_SDK_DESIGN §10).

The ordered transitions are: spawn creates a child with `.queued`; admission changes it to
`.provisioning`/`.running`; an approval changes it to `.awaitingApproval`; turn end with an armed
watch remains `.awaitingInput` plus `.waitingBackground`; a fired watch clears the disposition and
returns to `.running`; a clean settled turn publishes `.awaitingInput` plus `.completed` (or
`.finished`) and folds to `.done`, while failure/cancellation publishes `.error`/`.interrupted`.
`.queued` replaces the owner-only
`AppStore.orchestraQueuedWorkers` set (`Sources/NucleicCore/AppStore.swift:11574`), while
`.waitingBackground` continues to be authored at the same single-writer boundary in
`SessionController` (`Sources/NucleicCore/SessionController.swift:3228–3234`). The projection fold
maps those facts to `NucleicWorkerRunState`; it does not alter coordinator completion or sequence
advancement.

Every transition publishes the worker row before the derived supervisor rollup. The store's
revision makes both appear atomically in one folded snapshot; the owner does not publish a second
supervisor status. Descendant approval bodies use the tree-approval carrier, while attention
counts, queued/running/monitoring totals and WorkersWorkingBar content are derived from the rows.
This keeps lifecycle authority in `SessionController`/`OrchestraWorkerCoordinator` and rendering
authority in the projection without a second state machine.

---

## 6. Resume wiring (start-up & on-demand)

1. On launch, `WorktreeManager.reconcile` (WORKTREE_MANAGER §8) settles git vs DB; sessions
   left `active` become `interrupted`.
2. Opening an interrupted/finished session: `TranscriptReader` streams the JSONL into the UI
   (rebuilds view state + `last_seq`) — **no CLI involved**, the transcript is canonical.
3. If the user resumes the agent: `SessionController` calls `AgentBackend.resume(ResumeSpec)`
   with the stored `backend_session_id`; new events continue from `last_seq + 1`.
4. If the JSONL is missing/corrupt: degraded import from `native_transcript_path`.

---

## 7. Concurrency rules (Swift 6)

- All long-lived mutable state lives in `actor`s; UI state is `@MainActor`. No shared mutable
  globals.
- Cross-actor payloads (`AgentEvent`, `Decision`, `ApprovalRequest`, summaries) are `Sendable`
  value types — already true in the contracts.
- One consuming task per backend stream; `SessionController` serializes ingest. Fan-out to UI
  is via `AsyncStream` (or observation of an `@Observable` snapshot updated on `@MainActor`).
- `ProcessHost` owns the only references to child-process file handles; stdio is line-buffered
  to avoid NDJSON deadlocks (BACKEND_PROTOCOL note 7).
- GRDB writes go through the `DatabasePool` writer; reads use snapshots — no manual locking.

---

## 8. Open questions

1. **UI observation transport** — ~~`@Observable` snapshot diffing vs. an explicit
   `AsyncStream<SessionStateDelta>` per open session.~~ **Settled** as the leaning said:
   `@Observable` for the summary list, a scoped stream for the open transcript. The cost the
   question anticipated (re-diffing huge transcripts) was then attacked separately by the
   stable-prefix projector — `IncrementalTranscriptProjection.swift`, see
   TRANSCRIPT_INCREMENTAL_PROJECTION.md and MAIN_THREAD_PERFORMANCE_PLAN.md.
2. **fsync policy** — ~~per-line fsync vs. batched.~~ **Settled: batched.** `TranscriptWriter.sync()`
   is the durability point, called at turn boundaries and on approval persistence
   (`Transcript.swift:209`). The writer also runs on its own serial queue rather than the
   cooperative pool, precisely because a stalling `synchronize()` must not park a pool thread.
3. **Transcript compaction** — still open. Long sessions' JSONL can grow large; do we
   snapshot/segment (e.g. one file per N events) for faster paging, and prune partial-delta
   events after a message finalizes? No segmentation exists today; the render index
   (`TranscriptRenderIndex`) and the incremental projector took the pressure off paging instead.
4. **Single shared `SessionController` vs. per-session process supervision** — **settled** by
   shipping: one controller per session, each child process isolated behind `ProcessHost`, and
   parallel sessions run routinely. A crashed child ends its own session only.
