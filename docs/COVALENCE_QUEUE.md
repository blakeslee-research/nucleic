# Nucleic — Covalence: the mesh session work queue

> **Status (2026-07-12): implemented + tested** on top of the existing mesh-dispatch stack
> (`MeshDispatchScorer` / `RunnerPresence` casts / the durable `mesh_dispatch` queue) and the
> session-transfer engine (mesh P5). All wire changes are **field-additive** — no new
> `ClientMsg`/`HostMsg` tags, no new capability flags, `SyncProtocol.version` stays 1.
> Builds green: macOS (`NucleicApp`, `nucleicd`), iOS (xcodebuild), Linux (`nucleicd` +
> `NucleicProtocolTests` in a `swift:6.3-bookworm` container). Suites: `MeshDispatchScorerTests`
> (rebalance contracts), `WireMessageTests` (Covalence wire + legacy tolerance),
> `MeshDispatchQueueTests` (never-lands-locally), `SessionTransferTests` (covalence carry +
> mirror adoption).

## 1. What it is

> **Amended 2026-07-21: Covalence is mandatory.** The mesh stack — pairing, presence, casts,
> transfer, Carbon replication — always runs; the `covalenceEnabled` master gate is removed
> (a mesh of one is simply quiet). "Here" vs "Covalence" remains a per-chat *run-target*
> choice: mandatory means the subsystem, not the routing. This is a precondition for
> Carbon-native mesh locking (CARBON_SHARDING §17.6), which cannot sit behind a feature flag.

The composer on every device gains a **run target**: **Here** (the local device — unchanged
behavior) or **Covalence** (the mesh work queue). A Covalence job runs each turn on the optimal host
currently available on the user's Covalence mesh, under two invariants:

1. **Covalence never selects the issuing device.** "Covalence" means *anywhere on the mesh but
   here* — the device the job was issued from is excluded at dispatch AND from every later
   rebalance. (On iOS the non-Covalence option reads "This Mac" — the project's owning host —
   because a phone can't run sessions; every Covalence candidate is already "not here".)
2. **One host owns the session at a time** (the locked single-writer invariant), but ownership
   is *fluid between turns*: when a strictly better host opens after a turn, the session moves
   there via the ordinary 2-phase-commit session transfer.

## 2. Dispatch (the queue's front door)

- Mac: `NewChatComposer`'s Run-on menu → `AppStore.dispatchChatToMesh` — ranks
  `runnerPresenceByHost` peers (self excluded) with `MeshDispatchScorer.rank`, routes with the
  correlated idempotent `startChat(requestID:)` ack, clones-on-dispatch when only a
  `canCreateProjects` host is free, and **parks the job durably** (`mesh_dispatch`, GRDB v28)
  when no host can take it — retried automatically on presence change / peer connect.
- iOS: `StartChatComposer` → `RemoteStore.dispatchChatToMesh` — same shared scorer, same
  acknowledged dispatch, over the phone's live host connections.
- The request stamps `StartChatRequest.covalenceOriginDeviceID` (additive field): the issuing
  device. The target persists it on the session (`session.covalence_origin_device_id`, GRDB v29)
  — non-nil is what makes a session **Covalence-managed**.

## 3. Between-turn rebalancing (the queue's scheduler)

The session's current **owner** is the scheduler (only it holds the controller, so there is no
cross-device claim race). Two triggers arm a debounced sweep (`scheduleCovalenceRebalanceSweep`):

- a turn ends (`ingestUI`'s `.runFinished`, beside the presence republish), and
- a `runner.presence` cast changes — "a more optimal host opened" while a Covalence session sits
  idle here.

`rebalanceCovalenceSession` gates, in order: not already moving; `awaitingInput` (never mid-turn);
**nobody is typing a follow-up** (the `composer.typing` cast — casting doubles as the user-
intent veto); not an autoship chat (its post-turn merge pipeline must not race a transfer);
per-session cooldown (120 s). Then the shared, pure `MeshDispatchScorer.rebalanceTarget`
decides:

- candidates = presence-known peers, minus this host, minus `covalenceOriginDeviceID`, holders
  only (a rebalance never clones), `canReceiveSessionTransfer` only;
- move only when the best candidate beats the owner's load ratio by more than
  `rebalanceMargin` (0.15): at the default capacity denominator (8) a one-session imbalance
  never moves anyone, two does — and since the move itself shifts one session, a just-over-
  margin gap collapses to ~0 after the move. **No ping-pong by construction.**

The move is `AppStore.moveSession` — the existing transfer engine (quiesce, git bundle with
`haveSHAs`, 2PC, tombstone-before-commit, relaunch recovery). `SessionTransferRecord.
covalenceOriginDeviceID` (additive) rides the offer, so the **new owner inherits the management
duty** and keeps rebalancing/excluding the origin.

## 4. Casting keeps the transcript everywhere (cheap moves)

Small signals ride casts; the transcript itself rides the full-transcript mesh sync
(`canSyncTranscripts` → `TranscriptMirrorStore`), which already keeps active sessions mirrored
on every Mac. Covalence leverages that at transfer time — the transcript analogue of `haveSHAs`:

- The importer, at offer time, asks its environment for a mirror complete through the offer's
  `lastSeq` (`TransferImportEnvironment.mirroredTranscript`, default nil;
  `AppStore.mirroredTranscriptForTransfer` consults `mirrorStore.heldSeq`). Events carry
  canonical source-assigned seqs and are host-invariant, so a current mirror IS the transcript.
- It adopts the mirror into staging, marks the item complete, and the accept claims it via
  `TransferAccept.alreadyHaveItems` (additive; an old destination never claims, an old source
  ignores it and streams — the chunk path acks redundant chunks as duplicates).
- The coordinator skips streaming claimed items, so a between-turn Covalence move usually streams
  **only the git bundle** (itself prerequisite-based). Header rewriting at staging is
  unchanged; native (agent-memory) transcripts still stream — they aren't mirrored.

## 5. Wire + persistence delta (the §11.4 recipe, all-additive)

| Change | Where |
|---|---|
| `StartChatRequest.covalenceOriginDeviceID: String?` | `Dashboard.swift` (decode/encode-if-present) |
| `SessionTransferRecord.covalenceOriginDeviceID: String?` | `TransferMessages.swift` (custom `init(from:)`) |
| `TransferAccept.alreadyHaveItems: [TransferItemKind]` | `TransferMessages.swift` (decode-default `[]`, `resumeFrom` also decode-defaulted) |
| `MeshDispatchScorer.Candidate.canReceiveSessionTransfer` + `rebalanceTarget`/`loadRatio`/`rebalanceMargin` | `MeshDispatch.swift` (pure, platform-neutral) |
| `Session.covalenceOriginDeviceID` | `Session.swift` + GRDB **v29** (`covalence_origin_device_id TEXT`, nullable) |
| `TransferImportEnvironment.mirroredTranscript(…)` | `TransferChannel.swift` (defaulted extension — non-mirror hosts unchanged) |

No exhaustive-switch churn anywhere (no new envelope tags), which is what kept this change
compact.

## 6. Honesty notes / limits

- **Load signal is coarse**: `RunnerPresence.activeSessionCount / maxConcurrent` (Macs report
  nil ⇒ assumed 8), refreshed on change, not a heartbeat. No CPU/RAM/thermal signal yet — the
  margin + cooldown compensate; a battery/thermal field on the presence card is the natural
  next additive step.
- **Rebalance is owner-driven and holder-only.** A phone cannot order host A to hand a session
  to host B (no such wire verb), and a rebalance never clones a repo onto a new host — only
  dispatch does. Transfer-ineligible sessions (nvrsion, LFS/shallow/submodule repos, nested
  stacks, autoship chats) dispatch to Covalence fine but then stay where they land.
- **Old peers degrade gracefully**: an old host runs a Covalence job as an ordinary unmanaged
  chat (ignores the origin field); an old destination just receives the full transcript
  stream; an old source streams a transcript the destination already adopted (harmlessly
  acked as duplicates).
- The queued (parked) dispatch is durable on Macs only; a phone with zero reachable hosts
  reports "No Covalence host can take this chat" rather than parking (its host connections are
  the queue's substrate — a follow-up could park in `CastCache`-style local storage).
