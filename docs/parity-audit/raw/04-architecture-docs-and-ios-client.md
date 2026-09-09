<!-- Raw worker report captured 2026-09-03 by the supervising session. Read-only source material for docs/UI_PARITY_AUDIT.md; line numbers are as of commit ade56ce61 on dev. -->

Read-only review complete; no files changed and the worktree is clean.

Bottom line: the repository already specifies a common session/dashboard wire projection and explicitly promises unified Mac local/remote session UI. However, it also explicitly keeps Orchestra supervision app-side, while worker lineage and worker coordination state are absent from the shared DTOs. That contract gap explains the remote sidebar leak and missing worker surface.

## 1. Current documented decisions

### Ownership

[HYDRANGEA_SDK_DESIGN.md](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/hydrangea/docs/HYDRANGEA_SDK_DESIGN.md:21>) §1 says Hydrangea owns the mesh runtime, durability, continuity, transfer, transcript mirroring, dispatch/parked-work/rebalance, identity, persistence, cloud services, daemon, and wire vocabulary.

The explicit app-side sentence is:

> “Nucleic keeps what is genuinely the app: GUI, agent backends, container/VM management, and Orchestra — and consumes Hydrangea as an SDK through one facade, `HydrangeaNode`.”

The §1 non-goals sharpen this:

> “Agent backends, container and sandbox management, Orchestra supervision, and all UI stay in Nucleic. Hydrangea schedules and moves work; it does not run agents.”

Other relevant boundaries:

- SDK §3.3 makes the host delegate app-owned: session summaries/snapshots, approvals, input, interruption, queued-message cancellation, stalls, dashboard/todos, session mutation, diff/transcript projection, and catalogs.
- SDK §5.6 moves dispatch scheduling and parked work into `HydrangeaContinuity`, but actual agent start remains app-side through a delegate.
- RUNTIME_ARCHITECTURE §§1–2 retain `AppStore` and `SessionController` as the local state pipeline; `SessionController` is the sole session writer and SyncHost is a subscriber.
- Hydrangea locks are a deliberate exception: HYDRANGEA_SHARDING §§0, 17 moves the lock ledger and authority into Hydrangea, while LOCKING’s acquisition and Orchestra semantics remain normative.

SDK §3.4 also supplies the key rule for the requested change:

> if a viewer window or the phone renders it, it is SDK vocabulary; GUI-only layout is not.

Thus Orchestra execution can remain app-side, but any worker tree or worker state rendered on a peer Mac/iOS must become common SDK projection vocabulary.

### Session and dashboard projection

SYNC_PROTOCOL §§1–2 define the wire as a projection of the host/backend, not a second authority:

- Host owns canonical state.
- Clients subscribe and render.
- Application messages project `AgentEvent`s and approvals.
- `sessionList` and `sessionUpdated` carry session summaries.
- `snapshot` carries current summary, recent event tail, pending approvals, and cursor.
- Full transcript is fetched separately.
- Dashboard carries counts, activity, projects, todos, usage, and provider status feeds.

SYNC_PROTOCOL §5.2 says `sessionList` is a wholesale replacement. `sessionUpdated` replaces or appends one summary.

The current `SessionSummary` DTO in [WireMessages.swift:691](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/Sources/NucleicProtocol/Sync/WireMessages.swift:691>) includes identity/project, status/disposition, title/branch/sequence, diff, approval/question counts, favorite/archive, queued user messages, model/effort/routing, auto/autoship, context usage, timestamps, and transfer provenance. It contains no worker parent/root, worker role, batch, sequence placement, worker task, or worker run state.

`DashboardSnapshot` in [Dashboard.swift:160](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/Sources/NucleicProtocol/Sync/Dashboard.swift:160>) contains projects/todos/counts/activity/usage/status feeds. `WireProject.isNucleicControlled` gates Orchestra availability, but the dashboard has no worker tree.

`MeshDispatchRecord` is the durable queue for chats waiting for a mesh runner. It is not an Orchestra worker queue.

### Transcript mirroring and “no new wire carrier”

HYDRANGEA_SDK_DESIGN §5.5 and HYDRANGEA_SHARDING §3.4 establish:

- The canonical transcript is JSONL with host-assigned sequence numbers.
- `HydrangeaMirror` replicates that transcript byte-faithfully.
- Any Mac may serve an owned or mirrored transcript.
- The existing transcript mirror must not be duplicated as another Hydrangea stream.
- Native agent-memory transcripts are different and are not proactively mirrored.

SYNC_PROTOCOL §5.3 distinguishes:

- Cold subscribe: status, pending approvals, and a tail.
- Full transcript fetch: complete history after a sequence.
- Warm subscribe: replay after a cursor and continue live.

The strongest “no new carrier” precedent is OFFLINE_SESSION_LIFECYCLE_OPUS-4-8 §3.3:

1. Piggyback a revision on existing `SessionSummary`, `sessionUpdated`, `sessionList`, or dashboard messages.
2. Fetch authoritative state on connect.
3. Push state on change.

Its §5.3 says owner-side cascades are computed from the owner’s authoritative worker/session set, not shipped as commands to remote devices. If Orchestra state becomes a shared projection, the owner should still compute it authoritatively and publish a revisioned projection; clients must not infer it from stale session rows.

### v2 dialect and capability gating

HYDRANGEA_SDK_DESIGN §§7.2–7.4 establishes:

- `SyncProtocol.version` 2 means the `hydrangea*` wire dialect.
- v2 hosts accept v1 and v2.
- v2 clients retry once with legacy v1 when an older host rejects the handshake.
- v1 peers receive `carbon*` discriminators; v2 peers receive `hydrangea*`.
- Decoding accepts both dialects indefinitely.
- Additive fields remain version 1 when possible.
- The 234-file v1 ABI corpus remains byte-frozen; a v2 corpus is added.

HYDRANGEA_SHARDING §8.1 and HYDRANGEA_RUNNER §11.2 establish the capability convention:

- `WireCapabilities` fields decode absent as `false`.
- A new client-to-host verb must not be sent unless the peer advertises its capability; unknown `ClientMsg` tags throw/disconnect.
- New host messages require `SyncClient.Event` handling and all exhaustive-switch branches.
- New additive fields should use decode-defaulted optionals.
- Buttons and controls are hidden/disabled when the relevant scope or capability is absent.

There is a documentation inconsistency: older SYNC_PROTOCOL prose says unknown client tags become `.unknown`, while the authoritative implementation guidance in HYDRANGEA_RUNNER, HYDRANGEA_SHARDING, and `MessageEnvelope` says client decoding throws. The latter is the behavior a worker projection plan must follow.

### UI parity and GUI-client language

There are explicit parity statements:

- SDK §1 describes Nucleic as the app/GUI client of `HydrangeaNode`.
- The “Mac sidebar — unified local/remote representation” section in MESH_TRANSFER says peer Macs’ projects and sessions are represented “identically to local ones,” through one abstraction layer.
- That section specifies shared project/session rows, selection, origin markers, and common verbs.
- HYDRANGEA_RUNNER §3 says runner projects/sessions use the same representation as a sibling Mac.
- UX_MACOS §8 says Mac and iPhone are two renderers of the same authority.
- UX_IOS §§1 and 9 say the phone is a pure projection and two renderers share one host authority.

The parity promise is currently incomplete. MESH_TRANSFER still calls panels, worktree chrome, git operations, and some controls local-only, while UX_MACOS §8 explicitly says its mapping omits Orchestra/subagent panels. The docs do not yet promise that a remote Mac or iPhone can render the Orchestra worker tree or composer worker surface.

## 2. Documentation amendments needed

The minimum coherent change is not necessarily to move Orchestra execution into Hydrangea. It is to distinguish “Orchestra supervision remains app-side” from “Orchestra state rendered remotely is common SDK projection.”

- **HYDRANGEA_SDK_DESIGN §§1, 3.3, 3.4:** preserve app-side agent execution/supervision, but define an SDK-owned Orchestra projection contract. Add host observation/control delegate methods and events for worker state, worker questions, and authorized replies.

- **HYDRANGEA_SDK_DESIGN §3.4:** add stable, `Codable`, `Sendable`, decode-compatible DTOs for:
  - worker/session identity, direct parent, root supervisor, owning host;
  - task label and worker role;
  - run states, explicitly including `monitoring`/`waitingBackground`;
  - batch and sequence placement, ordering/dependencies, outstanding counts;
  - queued/prepared workers and their queue reason;
  - supervisor questions, answers, resolution, and stale/closed state;
  - projection revision/cursor/epoch for resync.

- **HYDRANGEA_SDK_DESIGN §§5.5–5.6:** state that transcript mirroring and mesh dispatch are not substitutes for Orchestra projection. The dispatch queue is queued chat placement; Orchestra batches/sequences are supervision state.

- **RUNTIME_ARCHITECTURE §§4, 5.1, 8:** document how each worker lifecycle transition updates the common projection. Preserve the current semantics that:
  - `waitingBackground` is not done;
  - `monitoring` remains outstanding;
  - `runningCount`, batch completion, and sequence advancement include monitoring workers;
  - worker supervision may span multiple supervisor turns;
  - state is persisted/reconstructed after relaunch.

- **SYNC_PROTOCOL §§5.1–5.4:** define the carrier and listing semantics. The protocol must decide whether:
  - worker summaries are nested under the supervisor;
  - `sessionList` includes workers marked as workers;
  - workers are omitted from top-level lists and supplied in a supervisor projection;
  - a separate `OrchestraSnapshot` rides inside `snapshot`/`dashboard`.

  It must also define stable IDs, owner host, revision/cursor behavior, reconnect replay, and what happens when the parent is archived, moved, or temporarily unavailable.

- **SYNC_PROTOCOL §§5.1–5.4 and `Approval` docs:** add a separate worker-question interaction. `nucleic_ask_supervisor` is not an ordinary user approval and should not be disguised as `ApprovalRequest`. Define authorization, routing to the supervisor owner, answer correlation, stale replies, disconnect behavior, and whether the remote Mac/iPhone may answer or only observe.

- **OFFLINE_SESSION_LIFECYCLE_OPUS-4-8 §§3.3, 5.3:** amend the statement that remote devices do not know the worker set. They may not compute owner-side cascades, but they can consume an owner-authored worker projection. Define how that projection is cached and healed.

- **HYDRANGEA_SHARDING §8.1, §8.6 and D13:** retain “Hydrangea shard/lock cases are inert on iOS,” but do not make common Orchestra projection cases inert if iOS is expected to render parity. New Orchestra host events would require active iOS handling.

- **LOCKING §§8, 9.2, 11.1–11.6:** extend the current lock/tree contract with worker lineage, task identity, batch/sequence placement, queued state, run state, supervisor lock owner, scope changes, and rebind status. The existing rule that the supervisor—not the worker—is the lock holder must remain explicit in the projection.

- **MESH_TRANSFER Mac-sidebar section, UX_MACOS §8, UX_IOS §§1/9, HYDRANGEA_RUNNER §3:** document the remote worker tree and composer surface. The remote Mac must filter worker sessions from the main sidebar using authoritative projection data, not local-only `spawnedBySessionID`. iOS needs a stated choice: full read-only worker tree, a compact worker card, or deliberate omission.

The implementation currently documents the missing boundary directly: [Session.swift:73](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/Sources/NucleicCore/Session.swift:73>) defines worker lineage, while the comment at [Session.swift:79](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/Sources/NucleicCore/Session.swift:79>) says it is not carried on the wire. The remote Mac’s worker rollup is consequently disabled in [SessionDetailView.swift:1691](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/Sources/NucleicApp/SessionDetailView.swift:1691>).

## 3. What the iOS client actually models

### Session list

[RemoteStore.swift:10](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:10>) aliases the wire `SessionSummary` directly as `WireSessionSummary`. The store explicitly calls itself a pure host projection and says it invents no canonical state at [RemoteStore.swift:14](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:14>).

It maintains:

- flat `sessions`;
- dashboard projection;
- open session ID;
- open transcript events;
- open approvals;
- per-host capabilities and connection state.

The `SessionSummary` fields available to iOS are identity/project, status/disposition, title/branch/sequence, diff, approval/question metadata, favorite/archive, queued user follow-ups, model/effort/routing, auto/autoship, context usage, timestamps, and moved/arrived provenance. There are no worker lineage or Orchestra coordination fields.

`SessionsView` uses `store.liveSessions` at [SessionsView.swift:14](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Views/SessionsView.swift:14>) and groups only by Needs You, Running, and Done. `liveSessions` is merely `sessions.filter { !$0.archived }` at [RemoteStore.swift:1023](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:1023>). Archived chats are the only hidden/grouped category.

`SessionRow` uses status/disposition, title, favorite, project/host provenance, pending approval count, diffstat, autoship, and an Orchestra marker. The Orchestra marker is only inferred from the effort sentinel at [SessionsView.swift:189](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Views/SessionsView.swift:189>); it is not a worker tree.

RemoteStore merges all connected Macs into one flat aggregate at [RemoteStore.swift:1713](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:1713>). Therefore a worker summary would appear as an ordinary top-level session on iOS too.

### Chat rendering

Opening a session:

- seeds the local projection cache;
- subscribes for a snapshot and live events;
- merges the snapshot tail by sequence;
- loads the full transcript when `canSyncTranscripts` is advertised.

The snapshot DTO is summary + recent events + pending approvals + cursor, as shown at [WireMessages.swift:905](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/Sources/NucleicProtocol/Sync/WireMessages.swift:905>). RemoteStore merges those at [RemoteStore.swift:1521](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:1521>) and opens the full transcript at [RemoteStore.swift:2242](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:2242>).

`SessionCache` is explicitly a bounded projection cache, never canonical state. The transcript view folds raw `AgentEvent`s into render rows; [TranscriptProjection.swift:4](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Views/Transcript/TranscriptProjection.swift:4>) describes this.

iOS has a limited transcript-level notion of Orchestra:

- It recognizes `nucleic_worker`, legacy `nucleic_subagent`, and `nucleic_supervise`.
- It renders a worker/subagent spawn as a gold `SubagentCard`.
- It renders a transcript fan-out as an `OrchestrationCard`.
- Its `WorkerRunState` is only `running`, `done`, or `failed` at [ToolGroupRow.swift:240](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Views/Transcript/ToolGroupRow.swift:240>); it has no `monitoring` state.
- It has no worker session tree, batch/sequence view, queued-worker view, or composer worker pop-up.

This is historical transcript interpretation, not live Orchestra session projection.

### Approvals and questions

Generic approvals use `ApprovalRequest` fields: ID, session ID, tool call/name, input, title, risk, suggested decision, and timestamp. `ApprovalCardView` implements the first-responder-wins interaction at [ApprovalCardView.swift:4](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Views/ApprovalCardView.swift:4>). Approval requests arrive into `openApprovals` at [RemoteStore.swift:1591](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:1591>), and replies route to the owning host or temporarily queue for reconnect at [RemoteStore.swift:2925](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:2925>).

`AskUserQuestion` is a specialized user-facing approval-like card, not a supervisor question. `SessionDetailView` selects it at [SessionDetailView.swift:631](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Views/SessionDetailView.swift:631>). The card collects choices and sends them inside `Decision.allow(updatedInput:)` at [AskUserQuestionCardView.swift:222](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/ios/NucleicRemote/NucleicRemote/Views/AskUserQuestionCardView.swift:222>).

`pendingQuestionCount` in `SessionSummary` refers to this active `AskUserQuestion` block. It does not represent `nucleic_ask_supervisor`.

The worker question path is separate: `SessionController` registers `nucleic_ask_supervisor` only for machine-spawned workers, and explicitly says such a worker has no user to click at [SessionController.swift:799](</Users/blakeslee/.nucleic/control/nucleic/.nucleic/worktrees/brisk-harbor-ibis-uame/Sources/NucleicCore/SessionController.swift:799>). iOS currently receives no dedicated supervisor-question projection or interactive-card route.

## 4. Conventions the plan must respect

- **Byte-identical convergence:** HYDRANGEA_SDK_DESIGN §8.2 makes `hydrangea/` authoritative for moved code, freezes monorepo copies except mechanical ports, and gates them with a normalized full-tree diff. Raw fixture pairs compare bytes; the ABI corpus alone does not prove adapter parity.
- **Wire corpus:** SDK §7.3 retains the 234-file byte-frozen v1 corpus and adds v2 fixtures.
- **Dialect negotiation:** SDK §7.2, not older “version stays 1” text, is authoritative.
- **Capabilities:** new client verbs require a capability advertised by the host. New additive fields should decode safely when absent. A worker-question answer or worker-management verb therefore needs a capability and scope decision; a read-only projection field can generally be additive.
- **iOS compiler gate:** HYDRANGEA_RUNNER §§11.1–11.2 state that `swift build` never compiles iOS. New protocol cases break iOS `RemoteStore` and `HostConnection` switches but are detected only by `xcodebuild`.
- **Platform matrix:** HYDRANGEA_SHARDING §16 requires protocol/core tests on Linux and Darwin plus iOS `xcodebuild`; Hydrangea shard/lock cases remain inert on iOS.
- **Load-sensitive tests:** `Tests/NucleicCoreTests/Support.swift` documents serialized Hydrangea-node overrides because parallel suites produced load-sensitive failures and even a 900-second bundle wedge. MESH_TRANSFER’s Known test-isolation note documents the related container/Keychain deadlock and task-local test settings.
- **Projection equivalence:** `TRANSCRIPT_INCREMENTAL_PROJECTION` requires incremental and whole-stream projections to be equivalent for every prefix. A worker projection should have the same snapshot/delta convergence tests.
- **Existing Orchestra coverage:** LOCKING §10 already covers worker siblings, scope refusal/widening, supervisor-held locks, inheritance, and handoff. Those tests need remote projection, reconnect, mixed-version, and worker-filtering cases.

## 5. Open decisions for the owner

1. Does Hydrangea own canonical Orchestra lifecycle state, or does Nucleic own it while Hydrangea owns only the shared DTO/projection and transport?
2. Is the worker tree nested in each supervisor’s session snapshot, included in dashboard/session summaries, or delivered by a separate projection message?
3. Are workers omitted from top-level session lists, or included with an authoritative `isWorker`/parent/root marker for every client to group?
4. What is the complete wire-visible lifecycle: queued, running, monitoring, waiting for supervisor, done, failed, cancelled, parked, and resumed?
5. How are batch/sequence dependencies, outstanding counts, reassignment, one-worker/one-task identity, and rebind represented?
6. May a remote Mac or iPhone answer `nucleic_ask_supervisor`, and what scope/capability, responder-wins, stale-question, and reconnect rules apply?
7. What does “identical front-end” mean across Mac and iOS: identical data and actions, or an actual worker panel/popover on every platform?
8. What worker projection remains viewable when the owner is offline, after transfer, or from a third Mac holding only a transcript mirror?
