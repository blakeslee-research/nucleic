# Nucleic — Hydrangea: the mesh session work queue

> **Status (2026-07-12): implemented + tested** on top of the existing mesh-dispatch stack
> (`MeshDispatchScorer` / `RunnerPresence` casts / the durable `mesh_dispatch` queue) and the
> session-transfer engine (mesh P5). All wire changes are **field-additive** — no new
> `ClientMsg`/`HostMsg` tags, no new capability flags, `SyncProtocol.version` stays 1.
> (Superseded by HYDRANGEA_SDK_DESIGN.md §7.2: version bumps to 2 with supported-version
> negotiation at the `hydrangea*` wire cutover.)
> Builds green: macOS (`NucleicApp`, `nucleicd`), iOS (xcodebuild), Linux (`nucleicd` +
> `NucleicProtocolTests` in a `swift:6.3-bookworm` container). Suites: `MeshDispatchScorerTests`
> (rebalance contracts), `WireMessageTests` (Hydrangea wire + legacy tolerance),
> `MeshDispatchQueueTests` (never-lands-locally), `SessionTransferTests` (hydrangea carry +
> mirror adoption).

> **Project-materialization amendment (2026-09-13).** Dispatch now has an additive Mac-only
> materialization tier and additive capability/presence fields. Old peers decode them as false or
> empty; `SyncProtocol.version` and the existing transfer protocol remain unchanged.

> **Evacuation amendment (2026-09-26).** [AGENT_EVACUATION.md](AGENT_EVACUATION.md) specifies
> moving every session off a host that is leaving (low battery, lid closed off AC, a runner being
> stopped). It is not started. Four statements below were already out of date:
>
> - **§3 is node-owned.** `rebalanceHydrangeaSession` no longer exists. The sweep, its 3 s
>   debounce, the 120 s cooldown and the single-flight guard live on the node
>   ([`HydrangeaNodeRebalance.swift`](../hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodeRebalance.swift)).
>   The app only lists eligible sessions (`AppStore.nodeRebalanceCandidates`). A candidate needs a
>   persisted origin, so a Here session never rebalances.
> - **§4, native transcripts.** The shard layer now mirrors them, but the importer adopts only the
>   canonical mirror, so they still stream. Adopting them is AGENT_EVACUATION R9.
> - **§6, autoship.** Autoship chats are excluded from rebalance only. The transfer accepts them,
>   so a manual move works.
> - **§6, "no such wire verb".** It exists: `requestSessionTransfer` asks an owner to move a
>   session, gated by `canTransferOnRequest`. The owner's `requireTransferPeer`
>   ([ConnectionHandler.swift:993](../hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift))
>   accepts it only from a `.control` peer that can own sessions, so a phone's request is refused.
>
> When evacuation lands, it changes these:
>
> - **§1 and §7, Here sessions.** Evacuation moves them, because it is not optimization: the host
>   is leaving. It also moves autoship chats once their merge pipeline finishes. Its only excluded
>   refuge is the departing host, so a Hydrangea session can land on its origin; §1's invariant 1
>   binds dispatch and rebalance, not evacuation. The return hand-off (R12) offers to bring
>   evacuees home, which honours the Here choice.
> - **§6, load signal.** The battery field §6 anticipates is R8: `powerSource`, `batteryBucket`,
>   `alwaysOn` and a `departing` notice on `RunnerPresence`. Every scorer skips a departing host.
> - **§6, the phone.** R12 adds `requestEvacuation`, which a phone may send.
> - **§6, sessions that stay where they land.** An evacuation reports each one as stranded, with
>   its reason (R13). Resuscitation is their fallback once its fence exists.

## 1. What it is

> **Amended 2026-07-21: Hydrangea is mandatory.** The mesh stack — pairing, presence, casts,
> transfer, Hydrangea replication — always runs; the `hydrangeaEnabled` master gate is removed
> (a mesh of one is simply quiet). "Here" vs "Hydrangea" remains a per-chat *run-target*
> choice: mandatory means the subsystem, not the routing. This is a precondition for
> Hydrangea-native mesh locking (HYDRANGEA_SHARDING §17.6), which cannot sit behind a feature flag.

The composer on every device gains a **run target**: **Here** (the local device — unchanged
behavior) or **Hydrangea** (the mesh work queue). A Hydrangea job runs each turn on the optimal host
currently available on the user's Hydrangea mesh, under two invariants:

1. **Hydrangea never selects the issuing device.** "Hydrangea" means *anywhere on the mesh but
   here* — the device the job was issued from is excluded at dispatch AND from every later
   rebalance. (On iOS the non-Hydrangea option reads "This Mac" — the project's owning host —
   because a phone can't run sessions; every Hydrangea candidate is already "not here".)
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
- The request stamps `StartChatRequest.hydrangeaOriginDeviceID` (additive field): the issuing
  device. The target persists it on the session (`session.covalence_origin_device_id`, GRDB v29)
  — non-nil is what makes a session **Hydrangea-managed**.

Placement uses one strict tier order for preview and execution: an exact applied holder whose pin
passes live proof, then a projection-ready host advertising `canMaterializeProjects` and custody
for every exact pinned generation, then a `canCreateProjects` cloner with a sanitized clone URL.
Both local and normal forge-cloned enrolled projects prefer materialization whenever a complete
paired pin exists; clone remains the fallback for a missing pin, missing custody, or a capture
budget refusal. Shallow, partial/promisor, and LFS repositories are unenrolled and clone-only for
non-holders. An unpinned request without a safe fallback parks with the precise reason
`.projectContentPolicyExcluded`, `.unenrolledWithoutClone`, `.noDurableProjectState`,
`.captureBudgetExceeded`, `.noDecryptingHost`, or `.noFreeHost`. The tier order is normative and is
stated once in
[HYDRANGEA_MATERIALIZATION.md §4](HYDRANGEA_MATERIALIZATION.md#4-placement-capability-and-eligibility):
**exact applied holder → exact-key materializer → sanitized-URL cloner.** "Holder" alone is never
enough — a holder whose content does not satisfy the exact pin is not an applied holder and is not
preferred over a materializer on that ground.

The cloner tier's URL is **sanitized at publication and repaired at execution**. Publication is
network-only: URL credentials and the scp username are stripped, `https`/`ssh`/`git`/`file` schemes
are accepted with a `URLComponents` cross-check and a non-empty host, bracketed **IPv6 literal
authorities** (`ssh://[2001:db8::1]/repo.git`) are accepted like any other host, and a leading `-`,
any whitespace or control character, and a scheme-position case-insensitive `ext::` prefix are all
refused. At the receiver, `ProjectDescriptor.receiverCloneURL(_:)` restores Git's conventional SSH
user: a **userless scp form defaults to `git@`** (`example.com:org/repo.git` ⇒
`git@example.com:org/repo.git`), a URL-form remote is returned unchanged, and every refusal is
`nil` rather than a best-effort string. Password-shaped scp authorities, `localhost:/...`,
`file://`, and bare local paths are never published at all.

Assignment becomes sticky as soon as acquisition may have reached a destination. A terminal
create refusal excludes that host and ranking may continue; an ambiguous create or start keeps the
same host, request ID, pin, and acquisition in the durable row. Retry therefore cannot start a
second writer elsewhere. A first reconstruction replies `.materialized`; dispatching the same pin
again resolves `.held`; origin fallback replies `.cloned`. UI progress follows `.capturing`, then
`.materializing` or `.cloning`, then `.starting`, and finally `.waiting` if the row remains parked.
Rebalance and explicit session transfer remain holder-only and continue to use the existing
two-phase transfer machinery. Materialization acquires a *project*; it never moves a session, and
it is not a transfer item kind.

**Dispatch is a node surface (amended 2026-08-16, Hydrangea Phase 6).** On a Mac the acknowledged
arm above no longer terminates in `AppStore`: the inbound frame is re-pointed at the node, which
owns ranking, parking, the drain and the presence republish, and calls back into the app through a
dispatch delegate for the actual chat start and the presence card. `AppStore.dispatchChatToMesh`
and the legacy drain remained reachable as the rollback arm, chosen by the node-rollout selector.
Both arms emitted the same feed events and shared the same idempotency window, so everything
described above still reads true from the outside. *(Amended 2026-08-18: past tense. Selector
retirement deleted the node-rollout selector and this app-side rollback arm together —
`AppStore.dispatchChatToMesh` and the legacy drain are gone and the node path is unconditional, so
there is only one arm now. There is no runtime dispatch rollback; rollback is `git revert` of the
retirement commits. The GRDB `mesh_dispatch` arm in §5 is a different, surviving mechanism. See
HYDRANGEA_SDK_DESIGN.md §9.1.)*

**The "Accept Hydrangea-dispatched chats" toggle gates mesh dispatch only.** It is consulted on the
acknowledged (requestID-bearing) path and nowhere else. A chat-start frame *without* a requestID is
the phone/peer **remote-control** feature — "start a chat on that Mac" — which is a different
bridge method, a different delegate, and is deliberately **not** gated by this toggle. Turning
dispatch off does not stop you starting a chat on your own Mac from your phone.

**Record id ≠ requestID.** A parked row's record id is the *queue record's* identity — minted when
the job parks, used for viewer removal and for dedupe inside the queue. The dispatch `requestID` is
the *correlation* identity carried on the wire and matched against the target's 600 s idempotency
window. They are independent by design: a retry of a parked job **reuses the original requestID**,
so a target that already ran it answers from its cache instead of starting a second chat, while the
record id stays constant across every retry attempt.

## 3. Between-turn rebalancing (the queue's scheduler)

The session's current **owner** is the scheduler (only it holds the controller, so there is no
cross-device claim race). Two triggers arm a debounced sweep (`scheduleHydrangeaRebalanceSweep`):

- a turn ends (`ingestUI`'s `.runFinished`, beside the presence republish), and
- a `runner.presence` cast changes — "a more optimal host opened" while a Hydrangea session sits
  idle here.

`rebalanceHydrangeaSession` gates, in order: not already moving; `awaitingInput` (never mid-turn);
**nobody is typing a follow-up** (an *editing* `composer.typing` entry — casting doubles as the
user-intent veto; a draft left settled in the shared composer rides the same cast to every device,
so it doesn't hold the veto open indefinitely); not an autoship chat (its post-turn merge pipeline must not race a transfer);
per-session cooldown (120 s). Then the shared, pure `MeshDispatchScorer.rebalanceTarget`
decides:

- candidates = presence-known peers, minus this host, minus `hydrangeaOriginDeviceID`, **holders
  only** — a rebalance never clones **and never materializes**; project materialization is a
  dispatch-time acquisition path only, and the session-transfer protocol is unchanged by it
  (`HydrangeaTransferMaterializationIntegration` is the named follow-up,
  [HYDRANGEA_MATERIALIZATION.md §11](HYDRANGEA_MATERIALIZATION.md#11-deferred-work)) —
  `canReceiveSessionTransfer` only;
- move only when the best candidate beats the owner's load ratio by more than
  `rebalanceMargin` (0.15): at the default capacity denominator (8) a one-session imbalance
  never moves anyone, two does — and since the move itself shifts one session, a just-over-
  margin gap collapses to ~0 after the move. **No ping-pong by construction.**

The move is `AppStore.moveSession` — the existing transfer engine (quiesce, git bundle with
`haveSHAs`, 2PC, tombstone-before-commit, relaunch recovery). `SessionTransferRecord.
hydrangeaOriginDeviceID` (additive) rides the offer, so the **new owner inherits the management
duty** and keeps rebalancing/excluding the origin.

**A committed-but-unconfirmed transfer counts as MOVED, not failed.** The 2PC transfer can commit
on the destination and then lose the acknowledgement on the way back. The scheduler treats that
outcome as a **successful move with the ack pending**: the session is recorded as gone to the
picked host, the transcript says so, and the origin does not retry it. Retrying is the dangerous
reading — the destination is already running the session, so a second move would either fight the
single-writer invariant or resurrect a session that has moved on. Relatedly, the per-session 120 s
cooldown is stamped **before** the transfer is attempted, not after it returns, so a crash anywhere
inside the transfer still leaves the cooldown on disk and the sweep cannot re-attack the same
session the moment the app relaunches. Both behaviors are pinned by test on the app arm and the
node arm alike.

## 4. Casting keeps the transcript everywhere (cheap moves)

Small signals ride casts; the transcript itself rides the full-transcript mesh sync
(`canSyncTranscripts` → `TranscriptMirrorStore`), which already keeps active sessions mirrored
on every Mac. Hydrangea leverages that at transfer time — the transcript analogue of `haveSHAs`:

- The importer, at offer time, asks its environment for a mirror complete through the offer's
  `lastSeq` (`TransferImportEnvironment.mirroredTranscript`, default nil;
  `AppStore.mirroredTranscriptForTransfer` consults `mirrorStore.heldSeq`). Events carry
  canonical source-assigned seqs and are host-invariant, so a current mirror IS the transcript.
- It adopts the mirror into staging, marks the item complete, and the accept claims it via
  `TransferAccept.alreadyHaveItems` (additive; an old destination never claims, an old source
  ignores it and streams — the chunk path acks redundant chunks as duplicates).
- The coordinator skips streaming claimed items, so a between-turn Hydrangea move usually streams
  **only the git bundle** (itself prerequisite-based). Header rewriting at staging is
  unchanged; native (agent-memory) transcripts still stream — they aren't mirrored.

## 5. Wire + persistence delta (the §11.4 recipe, all-additive)

| Change | Where |
|---|---|
| `StartChatRequest.hydrangeaOriginDeviceID: String?` | `Dashboard.swift` (decode/encode-if-present) |
| `SessionTransferRecord.hydrangeaOriginDeviceID: String?` | `TransferMessages.swift` (custom `init(from:)`) |
| `TransferAccept.alreadyHaveItems: [TransferItemKind]` | `TransferMessages.swift` (decode-default `[]`, `resumeFrom` also decode-defaulted) |
| `MeshDispatchScorer.Candidate.canReceiveSessionTransfer` + `rebalanceTarget`/`loadRatio`/`rebalanceMargin` | `MeshDispatch.swift` (pure, platform-neutral) |
| `Session.hydrangeaOriginDeviceID` | `Session.swift` + GRDB **v29** (`covalence_origin_device_id TEXT`, nullable) |
| `TransferImportEnvironment.mirroredTranscript(…)` | `TransferChannel.swift` (defaulted extension — non-mirror hosts unchanged) |

No exhaustive-switch churn anywhere (no new envelope tags), which is what kept this change
compact.

**Project materialization added no progress verb.** The acquisition path in §2 is carried entirely
by the fields and capability bits catalogued in
[HYDRANGEA_MATERIALIZATION.md §2](HYDRANGEA_MATERIALIZATION.md#2-vocabulary-and-authority-model) —
the exact pin, the two writer-discriminated heads, the Welcome-only `canMaterializeProjects` and
the Hello-only `canReadHydrangeaWriterHeads`, all additive and decode-defaulted. **No
materialization progress `HostMsg` was added**, deliberately: the observable surface is the phase
vocabulary this document already publishes (`.capturing`, `.materializing`, `.cloning`,
`.starting`, `.waiting`) plus local diagnostics, so a capture that takes minutes reports its phase
and nothing finer. Adding one is the named follow-up `HydrangeaMaterializationProgressWire`
([HYDRANGEA_MATERIALIZATION.md §11](HYDRANGEA_MATERIALIZATION.md#11-deferred-work)).

**Persistence delta, amended 2026-08-16 (Hydrangea Phase 6).** The parked queue's durable home
moved out of GRDB and into the node's own store: `<durability store root>/hydrangea/dispatch/
queue.json`, a single small JSON envelope (`version`, `records`, `deletionTombstones`,
`pendingLegacyOperations`, format **version 1**) replaced atomically on every mutation. Nothing on
the *wire* changed with it — every row of the table above still holds, no envelope tag or
capability flag was added, and this is not what bumps `SyncProtocol.version`.

**Schema note.** The GRDB `mesh_dispatch` table (migration **v28**, cited in §2) is **neither
dropped nor migrated**: it is left intact and readable as the rollback arm, and kept current by a
verified dual-write. *(Amended 2026-08-18: this sentence used to bound the dual-write "for as long
as the rollout selector can still choose the legacy arm". That bound is void — the
`HydrangeaNodeRollout` selector was deleted at selector retirement (HYDRANGEA_SDK_DESIGN.md §9.1) —
but the table and the dual-write are **not**. They are Phase 7's **data**-rollback arm, a different
mechanism from the selector's deleted code-rollback arms, and they survive untouched:
`DualWriteMeshDispatchStore` is still constructed at `AppStore.swift:2996`.)* The other
GRDB versions this document cites are unaffected — v29 added `covalence_origin_device_id` (the
`Session.hydrangeaOriginDeviceID` row above) and v30 only renamed that column's family; neither
concerns the queue table. Moving the existing parked rows into `queue.json` is a **copy, never a
move**: it is idempotent under a persisted marker and refuses to mark itself complete, or to serve
reads, on any row-count or content mismatch.

**The queue is an insert/delete set — it never updates a record in place.** A parked job is
inserted once; a retry does not rewrite it; the only ways out are landing and viewer removal, both
deletions. Deletions leave tombstones, so a re-import or a stale legacy row cannot resurrect a job
that already ran. That discipline is what lets the whole queue be one rewritten file instead of a
table with a mutation history, and it is why the record type needed only a `Codable` promotion to
become its own durable format.

## 6. Honesty notes / limits

- **Load signal is coarse**: `RunnerPresence.activeSessionCount / maxConcurrent` (Macs report
  nil ⇒ assumed 8), refreshed on change, not a heartbeat. No CPU/RAM/thermal signal yet — the
  margin + cooldown compensate; a battery/thermal field on the presence card is the natural
  next additive step.
- **Rebalance is owner-driven and holder-only.** A phone cannot order host A to hand a session
  to host B (no such wire verb), and a rebalance never clones a repo onto a new host — only
  dispatch does. Transfer-ineligible sessions (nvrsion, LFS/shallow/submodule repos, nested
  stacks, autoship chats) dispatch to Hydrangea fine but then stay where they land.
- **Old peers degrade gracefully**: an old host runs a Hydrangea job as an ordinary unmanaged
  chat (ignores the origin field); an old destination just receives the full transcript
  stream; an old source streams a transcript the destination already adopted (harmlessly
  acked as duplicates).
- **A crash mid-drain can duplicate one dispatch.** The drain deletes a parked record only after
  the target acknowledges the start, so a crash in the window between "target started the chat"
  and "record deleted" leaves the job parked and it is retried on relaunch. The retry reuses the
  original requestID, so a target still inside its 600 s idempotency window answers from cache and
  no second chat appears — but a target that has passed that window, or has itself restarted, will
  start the chat twice. The window is narrow and the failure is visible rather than silent, so it
  is an accepted limit rather than something closed with a second commit protocol over the queue.
- **Capture can refuse, and then you get a clone.** The producer's project-history capture runs
  under one shared budget (2,000,000 traversed objects, 8 GiB expanded, 256 MiB per object, 2 GiB
  ciphertext, 512 segments, 900 s). A repository past any of those publishes **no** pin and no
  head, so dispatch falls back to a sanitized clone — or, with nothing publishable, parks with
  `.captureBudgetExceeded`. Budget is a local producer outcome, never a wire enum or a scorer
  input, so a peer cannot see *why* a pin is missing; it only sees that it is.
- **A cloned acquisition is a degraded one.** `.cloned` reproduces the origin's default branch,
  not the source's exact two-head pin: uncommitted work, staged hunks, untracked files and the
  checked-out branch tip that a `.materialized` acquisition replays are simply not there. The
  distinction is visible in the acquisition result, and it is why materialization is preferred
  ahead of any cloner rather than treated as an optimization.
- **An ambiguous create parks in place rather than retrying elsewhere.** A create or start that
  times out **twice** keeps its assigned host, request ID, exact pin and acquisition in the durable
  row, because a second host cannot distinguish "never landed" from "landed and the reply was
  lost." A *terminal* refusal may exclude the host and continue down the tier order; ambiguity may
  not. The cost is that a genuinely dead host holds its parked job until presence changes — an
  accepted limit, and the same trade the duplication note above makes.
- The queued (parked) dispatch is durable on Macs only; a phone with zero reachable hosts
  reports "No Hydrangea host can take this chat" rather than parking (its host connections are
  the queue's substrate — a follow-up could park in `CastCache`-style local storage).

## 7. Remote environments (planned — added 2026-07-29)

The queue above moves whole *sessions*; Hydrangea's planned second service moves
*environments*. An agent keeps running exactly where it is, but the containers/VMs its tools
ask for may be served by **another mesh member** as remote environments: a Windows host's
agent leases a real macOS VM from a Mac in the mesh (the one subsystem WINDOWS_PORT can never
have locally); an Apple-silicon host leases a *native* x86_64 Linux VM/container from an amd64
member instead of emulating under qemu (and an amd64 member borrows native arm64 the other
way); any member leases a **Windows VM** from a Windows member — Hyper-V on Windows metal,
the same each-OS-served-natively-by-its-own-platform rule as macOS on Apple silicon — whose
WSL engine also serves the Linux classes cheaply, and an `android` class (WSA where present,
the Android Emulator durably) covers mobile-app work; a cloud runner leases tier-2 desktops
and macOS VMs from the user's own Macs.

How it relates to the queue's rules — deliberately different on each point:

- **The issuing device IS a legitimate target.** Invariant §1.1 ("Hydrangea never selects the
  issuing device") is about *where work runs*; here the session stays put, and the Mac in
  front of you serving a VM to a cloud session is precisely the feature.
- **Leasing itself changes no ownership.** The unit is a fenced, idle-reaped **lease** on the
  serving member, not a session transfer — a dead borrower can never pin a VM slot, and the
  serving member's own caps (`nucleic.macvm.maxConcurrent`, container caps) plus a per-class
  Settings opt-in govern what it will serve. (When co-location *does* move a leased session —
  last bullet below — that is the queue's ordinary rebalance acting on its ordinary rules,
  not the lease.)
- **Placement reuses the scorer, plus two preferences.** Candidates come from an additive
  `environmentProfile` on the `RunnerPresence` card (the presence-field extension §6
  anticipated: classes served, native/emulated arches, per-class capacity); the broker
  prefers native arch over emulation and LAN/tailnet paths over the relay (computer-use
  frames are heavy, and the live workspace mount pays a round trip per cold read), then
  falls back to the same least-loaded discipline as dispatch.
- **Wire and approvals follow the house recipe.** Capability-gated additive `env*` verbs
  (`WireCapabilities.canServeEnvironments`), E2EE end to end, and every environment tool call
  still surfaces on the *owning* session's approval pipeline before touching the serving
  member.

- **The workspace rides the lease as a live mount.** The environment sees the session's real
  worktree with local-virtiofs semantics — an owner-answered mesh file service the serving
  member bridges into the guest (FUSE → virtiofs / bind mount) — not a snapshot copied in and
  synced back.
- **Bad paths move the agent, not the bytes — and that IS this queue's job.** A lease's
  agent↔environment leg is thick (file service, exec streams, frames); the user's steering
  leg is thin (the same event stream a phone follows on cellular). When the owner's path to
  the serving member is poor — the hotspot-tethered laptop borrowing the desk Mac's VM — the
  §3 sweep gains a **co-location term** (fed by a measured peer-RTT path signal on the
  presence card, another of the additive fields §6 anticipated): a Hydrangea-managed session
  with an active or pending lease rebalances toward the member with the best path to the
  server, ideally the serving member itself, where the environment becomes local and the
  mesh-environment machinery drops out entirely — sessions and transcripts already replicate
  across the mesh, so the move is the ordinary between-turn 2PC transfer picking the session
  up where it left off. Every §3 gate applies (never mid-turn, typing veto, cooldown). A
  **Here** session is not auto-moved by default — "Here" is an explicit run-target choice —
  the UI offers the move instead, via the existing Move-to-Mac flow. An opt-in toggle
  (Settings ▸ Hydrangea ▸ "Move 'Here' sessions for a clear win",
  `nucleic.hydrangea.hereAutoMove`, default off) extends the sweep to Here sessions on a
  *clear purpose only* — an active or pending lease whose co-location gain crosses the
  path-quality threshold (reducing virtualization/container latency), never the ordinary
  load margin — under every §3 gate, with the move surfaced in the transcript.

*(Amended 2026-08-16: §6's "durable on Macs only" limit was a GRDB dependency, and Phase 6 removed
it — the parked queue is now a JSON file under the node's durability root, so any member with a
writable store can park and drain, including the headless and non-app members this section
contemplates as environment servers. The phone's behavior is unchanged for now — it still reports
"No Hydrangea host can take this chat" rather than parking — because it does not keep a durability
root, not because the queue needs a database.)*

*(Amended 2026-10-03: the owner re-phased this work **capacity first**. Before any lease ships,
the §3 sweep and dispatch become resource-aware — an additive `environmentProfile` on the
presence card lets the scorer prefer, and rebalance move quiescent sessions toward, members with a
free VM/container slot of the class a session needs, under every §3 gate (landed 2026-10-03).
Leases then follow as exec-only, their worktree visibility waiting on LiveProjectConvergence's
per-chat streaming rather than a bespoke sync, with computer-use after that, and serving
defaults to on for the same account's paired devices. It builds on the session-VM restore and
git-share fixes from `nucleic/keen-coral-quail-87nk` (merged 2026-10-03). See HYDRANGEA_RUNNER
§4.1's amendment.)*

Full design — broker seam, lease shape, the mesh file service, computer-use, honesty
notes — lives in [HYDRANGEA_RUNNER.md](HYDRANGEA_RUNNER.md) §4.1 (work-queue item §0.2/9).
