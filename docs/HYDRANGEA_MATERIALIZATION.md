# Nucleic — Hydrangea Project Materialization

> **Status: shipped (slices 1–6).** This is the sole normative reference for project
> materialization — the third project-acquisition path a mesh dispatch may take, between an
> already-current holder and `git clone`. It supersedes the scratch design that preceded it; the
> six per-slice contracts that drove implementation are archived, historical and non-normative, in
> [`design-history/hydrangea-materialization/`](design-history/hydrangea-materialization/README.md).

Related references, none of which this document replaces:

- [HYDRANGEA_SHARDING.md](HYDRANGEA_SHARDING.md) — the shard substrate: streams, crypto, key
  distribution (§4.3), placement, producer, store, replication, restore.
- [HYDRANGEA_QUEUE.md](HYDRANGEA_QUEUE.md) — mesh dispatch, the parked queue, rebalance.
- [HYDRANGEA_RUNNER.md](HYDRANGEA_RUNNER.md) — the cloud runner, the credential mesh, and runner
  project-key custody.
- [AGENT_RESUSCITATION.md](AGENT_RESUSCITATION.md) — session reconstruction, which *uses*
  materialization to bootstrap a missing project and is otherwise unchanged by it.
- [HYDRANGEA_SDK_DESIGN.md](../hydrangea/docs/HYDRANGEA_SDK_DESIGN.md) §5.6 and §10.7 — the node
  seam and the capability/ABI ledger.

---

## Contents

1. [Status, scope, non-goals](#1-status-scope-non-goals)
2. [Vocabulary and authority model](#2-vocabulary-and-authority-model)
3. [Producer capture](#3-producer-capture)
4. [Placement, capability, and eligibility](#4-placement-capability-and-eligibility)
5. [Project-key custody and distribution](#5-project-key-custody-and-distribution)
6. [Destination acquisition](#6-destination-acquisition)
7. [Retention, cap accounting, eviction](#7-retention-cap-accounting-eviction)
8. [Compatibility and platforms](#8-compatibility-and-platforms)
9. [Security invariants and failure behavior](#9-security-invariants-and-failure-behavior)
10. [Operations, diagnostics, tests](#10-operations-diagnostics-tests)
11. [Deferred work](#11-deferred-work)

---

## 1. Status, scope, non-goals

### 1.1 What shipped

A mesh dispatch that lands on a host which does not hold the project can now **reproduce that
project from Hydrangea shard content** instead of cloning it, and instead of refusing. The
destination stages a bare repository from two exactly pinned shard lanes, verifies the objects,
reserves a collision-free destination, renames it into place, registers the `Project`, replays the
source's root checkout, and commits `.materialized` tenancy — all behind a durable journal that a
crash can finish or roll back.

The three acquisition results are exactly `HydrangeaProjectAcquisition.held`, `.materialized` and
`.cloned` (`Sources/NucleicProtocol/Sync/HydrangeaMessages.swift`). Nothing else is reported, and
a host that can do none of them reports a typed unavailable reason rather than silently cloning.

Both macOS hosts and Linux headless `.cloud` runners materialize. Every enrolled **full** worktree
is a materialization source, including a forge clone: the pinned history is self-contained, so the
destination never fetches from origin to complete it.

### 1.2 Scope

In scope: capture of project-scoped history and root-checkout content, its writer-discriminated
publication, the exact pin that names it, dispatch-time placement and eligibility, project-key
custody and distribution to runners, the destination acquisition transaction, retention of what it
produced, and the security posture of all of the above.

### 1.3 Non-goals (owner decisions, not open questions)

- **Session transfer is unchanged.** An already-running session still moves by the existing
  two-phase transfer protocol. Materialization acquires a *project*; it never moves a session,
  and it is not a transfer item kind. Rebalance and explicit transfer remain **holder-only**.
- **No materialization progress `HostMsg`.** No wire verb reports capture or apply progress. The
  observable surface is the dispatch phase vocabulary the queue already publishes
  (`.capturing`, `.materializing`, `.cloning`, `.starting`, `.waiting`) plus local diagnostics.
  See [§11](#11-deferred-work), `HydrangeaMaterializationProgressWire`.
- **Windows materialization stays disabled.** Windows has no project-key custody and no
  materialization receiver; the capability is compiled false there. See
  `HydrangeaWindowsProjectKeyCustody` in [§11](#11-deferred-work).
- **Capture budget is not a capability.** Budget exhaustion is a local producer outcome, not a
  wire enum, DTO field, or scorer input.
- **Revocation is local-use suppression, never remote-erasure proof.** See [§5.5](#55-revocation).

---

## 2. Vocabulary and authority model

### 2.1 Roles

| Role | Meaning |
|---|---|
| **Holder** | A host with a registered `Project` row for this project UUID. |
| **Applied holder** | A holder whose local state satisfies the dispatch's *exact* pin under live proof — the pinned branches exist at the pinned tips and the pinned heads are applied. Answers `.held`. |
| **Materializer** | A non-holder that is projection-ready, advertises `canMaterializeProjects`, and can decrypt the pin's exact `(projectUUID, generation)` pairs. Answers `.materialized`. |
| **Cloner** | A host advertising `canCreateProjects` for which a sanitized clone URL is publishable. Answers `.cloned`. |

"Holder" alone is never sufficient: a holder whose content does not satisfy the pin is not an
applied holder, and is not preferred over a materializer on that ground.

### 2.2 Project namespace and writer lanes

Project-scoped content lives in the **nil-session** streams: `history` with `sessionID == nil` is
the project history lane, and `worktreeSnapshot` with `sessionID == nil` is the project
**root-checkout** lane. The literal `"worktreeSnapshot"` stream name is reused deliberately — no
new stream kind was minted — and the nil `sessionID` is what discriminates project scope from
session scope.

Project heads are **writer-discriminated**. The store keys them by
`HydrangeaStoredHeadKey { streamKey, writerDeviceID }`
(`Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift`), so two devices that both enrolled the
same project each own an independent lane and neither overwrites the other.

**Ordering exists only within one writer lane.** There is deliberately no global "newest project
head" and no wall-clock arbitration across writers: comparing `(ownerGeneration, snapshotSeq)`
across two writers is meaningless, and a clock-based tiebreak would make a wrong answer look
authoritative. A consumer resolves the lane it was pinned to, or it resolves nothing.

The local git anchors for the root-checkout lane are
`refs/nucleic/{carbon,hydrangea}/root-checkout/<projectUUID>/{wt,idx}` — the worktree tree and the
index tree — kept under the same hidden-ref discipline as session snapshots so the repo's own
`git gc` cannot reclaim live objects.

### 2.3 The exact two-head pin

`HydrangeaMaterializationPin` (`Sources/NucleicProtocol/Sync/HydrangeaMessages.swift`) is the whole
contract between a source and a destination:

```swift
public struct HydrangeaMaterializationPin: Sendable, Codable, Equatable {
    public let sourceDeviceID: String
    public let projectUUID: UUID
    public let history: HydrangeaPinnedHead
    public let rootCheckout: HydrangeaPinnedHead
    /// Default first; checked-out branch second when distinct.
    public let branches: [HydrangeaPinnedBranch]
    /// Short branch name returned by `git symbolic-ref --quiet --short HEAD`.
    public let headBranch: String
    public let headTipSHA: String
}

public struct HydrangeaPinnedHead: Sendable, Codable, Equatable {
    public let projectUUID: UUID
    public let stream: HydrangeaStreamKind
    public let writerDeviceID: String
    public let manifestID: String
    public let ownerGeneration: UInt64
    public let snapshotSeq: UInt64
    /// Absent means generation 1.
    public let keyGeneration: UInt64?
}

public struct HydrangeaPinnedBranch: Sendable, Codable, Equatable {
    /// Full `refs/heads/...` name.
    public let ref: String
    public let tipSHA: String
}
```

Exactly **two** heads: one history lane head and one root-checkout lane head. Each is named by
every coordinate that identifies it — project, stream, writer, manifest, owner generation,
snapshot sequence, key generation — so no looser match can be substituted. The pin is pure
vocabulary: it asserts nothing about whether those heads are held or whether the promised branches
are reachable. Every such claim is *checked* where it can be checked, at the destination.

A pin is either complete and exact or it is absent. There is no partial pin, no "nearest" head,
and no re-resolution of a pin against a different writer.

### 2.4 History coverage

`HydrangeaHistoryCoverage` (`Sources/NucleicCore/Hydrangea/HydrangeaManifest.swift`) has exactly
two values:

- `"full"` — a parentless group that stands alone.
- `"selfContainedDelta"` — a group whose negatives are all proven present in this same
  writer/generation/key lane.

**No pinned project history ever depends on an origin negative.** The destination performs no
`git fetch` to complete a materialization; if the closure is not self-contained, the pin is not
published. This is what makes a forge-cloned project a legal materialization source.

### 2.5 The project mutation fence

`HydrangeaProjectMutationFence` (actor,
`Sources/NucleicCore/Hydrangea/HydrangeaProjectMutationFence.swift`) serializes project-scoped
mutation against project-scoped capture. A constructed node owns exactly one.

**Writers come in two lanes.** `.integration` (autoship and manual merges, destination
materialization) and `.sessionTransfer` (outbound moves, inbound imports, transfer recovery).
Every writer excludes readers (periodic capture, the dispatch barrier), and writers in one lane
exclude each other, but the lanes are independent. A transfer spends its life waiting on the other
Mac without touching the project checkout; with one shared writer, a move that never got an answer
parked every merge in the project behind it. What an integration and a transfer could share is one
session, and that is arbitrated by the session claim: integration takes an exclusive session lease
after its project lease, so a merge refuses a chat that is moving and a move cannot start while its
chat is being merged.

A transfer holds its writer only while it changes the repository: the source until it tombstones
its copy, the destination until it has staged the session. Past those points each side only waits
on the other Mac, which may never answer, so the writer is released and the session claim alone
keeps the chat out of reach — a move stranded by a vanished peer blocks nothing but that chat.
Recovery, which runs on every peer change, leaves transfers that a live exchange in this process
still owns alone; the destination's own watchdog discards a half-received move whose source went
quiet before `ready` (safe: the source cannot have tombstoned), and hands a staged arrival whose
source never committed to the user as "Activate anyway / Discard".

An integration's wait for its writer is watched: the UI names what it is parked behind, and after
`AppStore.projectWriterWaitTimeout` (15 minutes, above every bounded holder) it fails with that
holder named rather than waiting out a wedged lease.

**Lock order is project before session.** Every site that needs both takes the project fence
first. There is no reverse-order acquisition anywhere.

---

## 3. Producer capture

### 3.1 What is captured

For every **enrolled full worktree**: the default branch tip, plus the checked-out branch tip when
distinct, plus a root checkpoint of the project's root checkout (worktree tree and index tree).

Excluded as materialization sources — they publish no pin and non-holders may only clone them:
**shallow**, **partial/promisor**, and **LFS** repositories.

### 3.2 First capture and reseed

First capture, and a recognized legacy reseed, stage:

1. a **parentless `full`** default-branch group;
2. when the checked-out branch is distinct, a **`selfContainedDelta`** current-branch group;
3. a **parentless root checkpoint**.

Both lane heads publish in **one transaction**. A consumer never observes a history head without
its matching root-checkout head, or vice versa.

### 3.3 Budget

The complete default-plus-current attempt shares one budget
(`HydrangeaSnapshotter.Budget`, `Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift`):

| Dimension | Limit | Field |
|---|---:|---|
| Traversed objects | 2,000,000 | `maxTraversedObjects` |
| Expanded bytes | 8 GiB | `maxExpandedBytes` |
| Per-object bytes | 256 MiB | `maxObjectBytes` |
| Ciphertext bytes | 2 GiB (`2_147_483_648`) | `maxCiphertextBytes` |
| Segments | 512 | `maxSegments` |
| Wall clock | 900 s | `maxDuration` |

The object dimension is `maxTraversedObjects`, not a unique-object count: traversal charges
`adding: 1` per visit, so two refs that reach the same object consume **two** units. The name is
the honest one — it bounds the traversal, which is the cost being bounded. A breach reports the
`.objectCount` dimension.

A budget refusal publishes **neither** pin nor head for that fingerprint. Dispatch then uses a
sanitized clone fallback when one is publishable; otherwise it reports `captureBudgetExceeded`.

### 3.4 Segmentation and pacing

Capture is segmented so no single relay payload exceeds the coordinator's
`defaultRelayPayloadLimit` of **4 MiB**
(`Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift`). Segment count is itself a budget
dimension (512), so a pathological repo fails the budget rather than producing an unbounded chain.

Capture runs under the project mutation fence (§2.5) and does not disturb user-visible git state:
porcelain, `HEAD` and the index checksum are equal before and after.

### 3.5 Atomic two-head publication

The history head and the root-checkout head publish together or not at all. A partially published
pair is not a smaller pin; it is no pin.

---

## 4. Placement, capability, and eligibility

### 4.1 Scorer tier order

The node scorer and the durable queue use the same three tiers for preview and for execution, in
this order:

1. an **exact applied holder** whose pin passes live proof;
2. a **projection-ready host** whose build advertises `canMaterializeProjects` in its Welcome,
   whose presence card says it is ready to materialize **now**, and which either advertises
   custody for **every** exact pinned generation **or** is a paired Mac or runner the origin may
   deliver those keys to (§5.1.1, `Candidate.originCanSupplyProjectKey`);
3. a **`canCreateProjects` cloner** with a sanitized clone URL — last among them, any host whose
   materialization already failed during this dispatch (`materializeExcluding`).

Within tier 2, hosts are ordered by **shard residency** (`MeshDispatchScorer.ShardResidency`)
before load: a host whose own heads reply already names both exact pinned heads (`.complete`),
then one holding any head on the pinned writer's history lane (`.partial` — only the gap has to be
fetched), then everyone else. A head is advanced only after a full closure audit (SHARDING
§5.4.8), so a reported head proves its closure is local. Residency is read from the same heads
replies the applied-pin proof is folded from (`HydrangeaNode.pinPlacementEvidence`), and never
promotes a host to tier 1: shards in a store are not a checked-out project. Hosts with
`.complete` residency are also listed in the request's `sourceCandidates` after the origin, so the
destination can fetch from a mirror rather than only from the origin's uplink.

A cloned enrolled project with a complete exact-key pin is **materialized before any cloner is
considered**. An absent or invalid pin, an unavailable key, or a budget refusal leaves the
sanitized clone fallback as the only path. That fallback is the **origin's** choice of a cloner
host; a materializer that fails never clones on its own (§6.7). Hydrangea is the backbone and a
clone is the last resort, so the composer's clone preview names why tier 2 was empty
(`MeshDispatchOutlook.cloner(hostName:hydrangeaBlocker:)`, §4.6).

Whenever the tier is missed, the node logs one line naming every gate each host failed —
`dispatch: materializer tier missed (cloning on <host>|no host); <host>: noKeyCustody,presenceNotReady; …`
— from `MeshDispatchScorer.materializerMisses`, which reads the same gates `rank` applies. Each host
is reported once per dispatch.

### 4.2 Capability bits

| Bit | Carrier | Rule |
|---|---|---|
| `WireCapabilities.canMaterializeProjects` | **Welcome only** | The host **build's** receive-direction promise that it understands writer-discriminated project content heads *and* can complete a materialization transaction. Static: a Welcome is sent once per connection. There is deliberately **no second host bit** for writer-head reads: this one carries both. Omitted ⇒ `false`. |
| `WireClientCapabilities.canReadHydrangeaWriterHeads` | **Hello only** | Whether this *client* can receive more than one writer-discriminated head for a bare stream key. Omitted ⇒ `false`, which is what makes mixed-version serving safe. |
| `RunnerPresence.canMaterializeProjects` | presence card | The **live** readiness predicate (§4.3); republished whenever it changes. **Omitted unless true.** |
| `RunnerPresence.decryptableProjectKeyGenerations` | presence card | Normalized, de-duplicated, sorted `HydrangeaDecryptableProjectKey` pairs. **Omitted when empty.** Claims only generations a custody read actually recovered — advertisement never creates a key. |

**Omission semantics are uniform**: absent decodes to false/empty. True-only encoding on the
presence card keeps an old peer's card byte-identical.

### 4.3 Build capability and live readiness

The two bits answer different questions and the materializer tier requires both. The Welcome
carries the static `AppStore.buildCanMaterializeProjects` — `true` on macOS and Linux, `false`
elsewhere. Until 2026-09 it carried the live predicate below, and because a Welcome is sent once per
connection, a peer that connected before its durability runtime finished starting kept `false` for
the life of that connection and silently fell to the cloner tier.

The presence card carries the live half, `AppStore.canMaterializeProjectsHere`
(`Sources/NucleicCore/AppStore.swift`), republished whenever a conjunct changes:

```swift
#if os(macOS) || os(Linux)
    !projectKeyQuarantineActive
        && !projectKeyMaterialCleanupPending
        && !projectKeyTombstonePersistencePending
        && projectKeyLifecycleGateOwners.isEmpty
        && hydrangeaNode != nil // a constructed node owns the single project mutation fence
        && hydrangeaDurabilityPort != nil
        && syncRunning
        && hydrangeaDurabilityDiagnostics.state == .running
        && hydrangeaDurabilityDiagnostics.producerGenerationID != nil
#else
    false
#endif
```

This is a **permanent compile-time platform branch plus live runtime conjuncts**. The temporary
staged-rollout build gate that stood here during slices 1–5 is deleted from both
trees; there is no rollout flag, no settings toggle, and nothing left to flip. The presence card
fails closed whenever any conjunct is false.

### 4.4 Writer-head proxy fences

Writer-discriminated heads cross the wire in both directions, and each direction has its own fence:
a host must not *serve* more lanes than the reader understands, and a landing host must not *send*
its fence heads to an authority that cannot keep the lanes apart.

**Serving side.** A host serves writer-discriminated heads to a client only if that client advertised
`canReadHydrangeaWriterHeads`. Otherwise `ConnectionHandler.hydrangeaHeadsForClient` projects the
head set down to the reader's own uniquely-proven lane
(`Sources/NucleicCore/Sync/ConnectionHandler.swift`), and a pushed `hydrangeaHeadAdvanced` for a
writer-discriminated key is re-derived from the local store snapshot and suppressed when it does
not survive that projection. The filter is correct **only** because its input is the local store's
canonical snapshot, which holds at most one head per `(streamKey, writerDeviceID)`; feeding it peer
inventory or a merged multi-device view breaks both halves silently.

**Release side.** The same lanes travel outward as the SHARDING §17.4 fence on a lock release, so
`PeerClient.hydrangeaLockRelease` (`Sources/NucleicCore/Sync/PeerClient.swift`, twin
`hydrangea/Sources/HydrangeaMesh/PeerClient.swift`) refuses locally, without sending, when any
`requiredHeads` entry is writer-bearing and the authority did not advertise
`canMaterializeProjects`. `PeerClient.isWriterBearingProjectContentHead` decides that: the two
project-scoped lanes (`history`, `worktreeSnapshot`) with `sessionID == nil` and an `ownerDeviceID`;
session-scoped and legacy writer-less heads are single-lane by construction and stay outside the
gate. An authority without the bit would key those heads by bare stream key and collapse two
writers' fences into one — the release-direction mirror of the serving-side failure above. The
refusal returns false, which keeps the claim for retry: the same fail-closed reading as an
unreachable peer, so a legacy authority is never worse off than it was. Pinned by
`Tests/NucleicCoreTests/HydrangeaWireLoopbackTests.swift`
(`writerBearingReleaseIsFencedByAMissingAuthorityBit`, which also asserts the claim is retained,
`writerBearingReleaseProxiesToACapableAuthority` and
`legacyFenceHeadsStillOnlyNeedHydrangeaServing`).

### 4.5 Sticky assignment and ambiguity

Once a create may have landed, the `assignedHostID`, the stable acquisition ID, the exact pin and
the assigned acquisition all stay **sticky**. A **terminal** refusal may exclude that host and
continue down the tier order. An **ambiguous** outcome — a create/start that timed out twice —
parks the job **on that assignment** rather than retrying elsewhere, because a second host cannot
distinguish "never landed" from "landed and the reply was lost."

### 4.6 Unavailable reasons

When no tier can serve, dispatch reports one typed reason and does not treat clone as a shard
source: `.projectContentPolicyExcluded`, `.unenrolledWithoutClone`, `.noDurableProjectState`,
`.captureBudgetExceeded`, `.noDecryptingHost`, `.identityConflict(hostName:)`,
`.hydrangeaNotReady(hostName:)`, `.noFreeHost`.

The three mesh-side Hydrangea reasons come from `MeshDispatchScorer.materializerMisses` over the
free hosts (`AppStore.materializerBlocker`), not from assumption: the host closest to qualifying
speaks, and an identity conflict outranks a key gap, then a missing materialize bit. Until
2026-10-02 every empty tier 2 with a pin and no clone URL read as `.noDecryptingHost`. The same
reason rides a clone preview as its `hydrangeaBlocker`.

The composer previews with the send's facts: it counts Macs the send would ask to share a key
with whether or not a clone URL exists (`meshDispatchPreviewFacts`), and folds the last heads
evidence probed for the exact pin (`AppStore.hydrangeaPlacementPreview`, 30 s TTL, refreshed off
the render path), so it names the same holder or shard-holding materializer a send would pick.

---

## 5. Project-key custody and distribution

The substrate is HYDRANGEA_SHARDING §4.3 and HYDRANGEA_RUNNER §6; this section states the parts
that materialization depends on and the slice-6 hardening.

### 5.1 The bundle

One canonical, versioned, all-project credential kind:
`CredentialKind.hydrangeaProjectKeyBundle`, raw value `"hydrangea-project-key-bundle"`. It is
sealed with `SealedCredentialBox` (ephemeral X25519 → HKDF-SHA256 → ChaChaPoly) with the
**credential-kind raw value bound as AAD**.

A producing Mac seals only when **all** of the following hold against the **authenticated** remote
device ID the transport reports — never against anything in the request:

- the peer is currently paired;
- its **local pin** is exactly `.cloud`;
- the requested 32-byte `sealingPublicKey` equals the key that same authenticated peer advertised
  in its own `credentialManifest`.

A `.mac` peer, a phone, an unpaired or unpinned peer, and a paired runner naming an attacker's key
all receive an envelope **with no project-key record**. Only an authenticated, paired `.mac` is a
producer.

### 5.1.1 Per-dispatch delivery to a paired Mac or runner

A Mac never receives the bundle, so a Mac that never enrolled a project cannot decrypt its shards.
With the user's consent, the origin seals that project's keys to the destination Mac inside the
materialization request instead (`WireHydrangeaMaterializeSource.sealedProjectKeys`, omitted from the
wire when empty).

Since 2026-10-02 a paired **runner** (`.cloud`) is also a delivery target, **without** a consent
grant (`AppStore.projectKeySharingNeedsNoGrant`): every paired runner is already sent this Mac's
whole bundle (§5.1), so sealing the same keys per request discloses nothing new. It covers the
window before a runner's bundle lands — just paired, a revision in flight, a project enrolled since
the last push — in which the runner would otherwise fall out of tier 2. A runner is never prompted
about. Its receiver is the same `AppStore.installDeliveredProjectKeys` (nucleicd hosts an
`AppStore`), and it opens the boxes with its device sealing key.

**Consent** is per paired Mac and device-local (`AppStore.projectKeySharingGrants`, UserDefaults
`nucleic.hydrangea.projectKeySharing`): allowed for individual projects, or for all projects via
the per-Mac toggle in Remote Access ▸ Peers. The app asks only when no host could take the dispatch
as a holder or materializer without delivery. It asks about one Mac at a time, at most once per
Mac and project every ten minutes, and waits 120 s before proceeding without it. A decline is
remembered, but "all projects" overrides it. Revoking the pairing or leaving the mesh drops the
grant. "All projects" means automatic delivery on each dispatch, **not** a bundle push.

**Eligibility** (`projectKeySharingHostIDs`): the pin names this device as its source; the host is
paired as a Mac or runner and its presence card says the same kind; its 32-byte sealing key was learned from its own
credential manifest; and its card does not already advertise every required generation. At seal
time the origin re-checks consent and reads custody. It delivers the required generations plus
generation 1 when held (the destination's enrollment probe reads generation 1). It delivers nothing
when a required generation is missing, **or when any of those keys was itself delivered to this
Mac**. An empty seal fails the attempt, and the node re-places the chat.

**Binding.** Each key is a `SealedCredentialBox` under the device sealing key. Its AAD is
`WireHydrangeaSealedProjectKey.additionalData`: the purpose string, project UUID, generation,
destination device, source device and acquisition request ID, each length-prefixed. So a box
lifted from one request cannot be replayed into another, sent by a different peer, or aimed at a
different Mac. The destination opens the boxes after the acquisition journal row is reserved and
before the engine runs, with the *authenticated* sender as the source. A box that won't open,
a key for another project, or a custody refusal is a terminal failure of that request.

**Foreign-key guard.** `HydrangeaKeyCustody.installDeliveredKey` records the slot in
`delivered.json`. A delivered key is:

- usable for decryption;
- **never** escrowed to the destination's iCloud Keychain;
- **never** entered into its producer inventory (`HydrangeaService.recordKeyEnrollment` skips it),
  so it is never sealed into a bundle for its runners;
- **never** re-delivered to another Mac.

Installing a different key into an occupied slot throws `deliveredKeyConflict`, and a suppressed or
quarantined slot throws `keyUnavailable`. Reinstalling the same key is idempotent.

### 5.2 Generations

The runner merges the bundle into one owner-only aggregate and retains **each unsuppressed
generation independently**. A higher generation does **not** remove an older one. Presence
advertises only the exact `(projectUUID, generation)` pairs a custody read can actually recover.

The aggregate survives a daemon restart at `$HOME/.nucleic/hydrangea-project-keys.json`, mode
`0600` under a `0700` directory.

### 5.3 Custody reads

`HydrangeaKeyCustody` (`Sources/NucleicCore/Hydrangea/HydrangeaKeyCustody.swift`) is the sole
authority that applies startup latching and durable suppression before returning a key. The vault
exposes exactly one internal generation-recovery closure, installed only at the custody binding
boundary; project-key aggregate bytes are not a general vault read API.

```swift
public func key(for uuid: UUID,
                onFailure: (@Sendable (HydrangeaKeyReadDiagnostic) -> Void)? = nil)
    -> HydrangeaCrypto.ProjectKey?          // delegates to generation: 1

/// Reads cache, disk, then recovery. An epoch change while recovery is outside the lock
/// discards the recovered value instead of reintroducing it after suppression or purge.
public func key(for uuid: UUID, generation: UInt64,
                onFailure: (@Sendable (HydrangeaKeyReadDiagnostic) -> Void)? = nil)
    -> HydrangeaCrypto.ProjectKey?
```

A failed read is **typed**, not a bare nil:

```swift
public struct HydrangeaKeyReadDiagnostic: Error, Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        case startupLatched
        case suppressionUnreadable
        case directoryIdentityChanged
        case directoryLockUnavailable
        case unsafeKeyFile
        case malformedKeyFile
        case recoveryFailed
        case persistenceFailed
        case unclassified
    }
    public let projectUUID: UUID
    public let generation: UInt64
    public let reason: Reason
}
```

Nine reasons, and the ninth is deliberate: `unclassified` is what the mapping's default branch
returns for a failure this slice does not name. A reason that is merely unnamed costs an operator
one investigation; a reason that borrows another's name sends them down the wrong path, so the
default branch never reuses `suppressionUnreadable` (or any other case) as a catch-all.

The sink logs exactly `hydrangea: project-key-read-failed project=… generation=… reason=…` — kind,
UUID, generation and reason code, never key bytes.

The project-key bundle stores have their own read-lock sink for the case where no project or
generation is in hand — the store-wide accessors (`availableKeyGenerations`, `currentPlaintext`,
`aggregateRevisedAt`, `landedProducerRevisions`, and the producer inventory's `producerRevision`).
A read that cannot take the directory lock still fails closed with nil/`[]`/`[:]`, but it reports
`hydrangea: project-key-store-read-lock-unavailable role=… errno=…` first, so a lock failure is
never indistinguishable from an empty store in the log. The role is a stable caller-selected label:
`custody`, `runner-aggregate`, or `producer-inventory`; the sink emits one line per `(role, errno)`
per process. Where the project and generation *are* known (`keyBytes(for:generation:)`), the
failure goes to the ordinary key-read sink as `directoryLockUnavailable` instead.

Suppression, quarantine and purge markers set `intentionallyAbsent`, so recovery is **not**
invoked for a slot that was deliberately removed; only a genuinely absent slot may be recovered.

### 5.4 Locking and descriptor-bound IO

**Advisory directory locks.** `HydrangeaAdvisoryDirectoryLock` provides cross-process exclusion for
custody and project-key stores, `Mode.shared` for reads and `Mode.exclusive` for mutations. It
opens the directory with `open(canonical.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)`
and then `fstat`s the descriptor, requiring `S_IFDIR`, `st_uid == geteuid()`, and mode exactly
`0o700`; anything else is `LockError.unsafeDirectory`. Re-entrancy is tracked with thread-dictionary
nesting keys.

Where the platform cannot provide the lock, it reports exactly once per canonical directory:

```swift
enum Diagnostic: Sendable, Equatable {
    case unsupportedSingleDaemonFallback(canonicalDirectory: String, errno: Int32)
}
```

The once-only `diagnosedUnsupportedDirectories` set keeps a hot read path from emitting the same
line repeatedly. Windows throws `unavailable(path:errno: -1)`.

**Lock order, stated once and never inverted:**

| Path | Order |
|---|---|
| Custody | `registryLock` (an `NSRecursiveLock`) → `Coordinator.lock` → keys-directory flock |
| Bundle stores | the store's `private static let processLock` (`NSLock`) → store-directory flock |

Both stores in `HydrangeaProjectKeyBundleStore.swift` take their static process lock **before**
`HydrangeaAdvisoryDirectoryLock.withLock`, and each reports its own fallback diagnostic. Export
attempts are bounded (`exportAttemptLimit = 3`).

**Descriptor-bound (TOCTOU-safe) reads.** `readKeyFile(_:directoryDescriptor:)`:

1. `openat(dirfd, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)`; `ENOENT` ⇒ nil.
2. `fstat` the opened descriptor: require `S_IFREG`, `st_uid == geteuid()`, and
   `mode & 0o7177 == 0` (owner-read/write only, no setuid/setgid/sticky, nothing for group or
   other).
3. `fstatat(dirfd, name, &named, AT_SYMLINK_NOFOLLOW)` and compare **both** `st_dev` and `st_ino`
   against the opened descriptor — the name must still resolve to the very file that is open.
4. Read exactly the expected key length (`readExpectedKeyBytes`); a short or long file is
   `malformedKeyFile`.
5. `revalidateOpenedDirectoryLocked` **before and after**, so a directory swapped mid-read is
   `directoryIdentityChanged` rather than a silently wrong answer.

Writes use `openat(..., O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)` — create-only,
never follow, owner-only from the first byte.

Project-key writers accept `SecretFile.write(_:to:) throws -> SecretFile.CommitState` only when it
returns `.committed`. `.notCommitted`, `.committedButNotDurable` and `.notOwnerOnly` are failures,
and a committed-but-not-durable rename must **not** trigger deletion of the installed destination.

### 5.5 Revocation

A per-project tombstone names `revokedThroughGeneration`. Landing it removes the covered
generations from the runner aggregate, purges local custody, and republishes presence before the
next dispatch drain.

The store first **preflights the complete candidate** (including fork and conflict validation); an
invalid candidate suppresses nothing. Only the exact slots in a successful plan are durably
suppressed, and the plan's aggregate-state digest is required at commit. A changed digest triggers
a bounded **three-attempt** re-preflight; suppression reconciles monotonically to the newest plan,
and older-plan-only suppression remains **explicit unresolved security work** rather than being
silently undone. There is no token-less commit fallback.

**This is local-use suppression. It is not proof that an offline or untrusted runner erased bytes
it already received.** Copy must never say otherwise.

A live producer revoke closes admission and drains leases first, then calls
`HydrangeaService.purgeProjectKeys(projectUUID:throughGeneration:)`, which suppresses and
directory-durably unlinks the old local generation before committing and announcing the
producer-inventory advance. A revoke **before** every protected shard has been re-keyed to the
successor generation is not a legal operation. Exactly one revoke attempt per project is in flight;
the coalesced worker skips a project already in flight rather than starting a second lifecycle
transaction that outlives the awaited call.

The generic vault `remove` API **refuses** the project-key kind: callers must use the verified
two-store aggregate purge.

### 5.6 Physical root proof

An **effectively overridden** Hydrangea root may be removable or bind-mounted, so purge keeps an
instance-owned launch proof. `StorageVolumeIdentity.physicalDeviceID: String`
(`Sources/NucleicCore/Storage/StorageDomain.swift`) is the physical-identity component:

- **Darwin:** `"darwin-iomedia:\(mediaUUID)"`, from `URLResourceKey.volumeUUIDStringKey` plus the
  IORegistry mounted-media UUID.
- **Linux:** `"linux-by-id:\(physicalAlias)"`, resolved through `/proc/self/mountinfo` →
  `/dev/disk/by-uuid` → `/dev/disk/by-id`, alongside `LinuxMountProvenance(root:mountPoint:)`.

The Linux alias is chosen by **exact partition match** first, then by a fixed priority, then
lexically:

```swift
if basename.hasPrefix("wwn-")      { return 0 }
if basename.hasPrefix("nvme-eui.") { return 1 }
if basename.hasPrefix("ata-")      { return 2 }
if basename.hasPrefix("scsi-")     { return 3 }
return 4
```

Empty physical device IDs are filtered in `StorageLocationPreflight`, and both resolutions must
produce a non-empty ID. **Missing physical identity makes only an *effective override*
unprobeable** — the default Application Support root needs no such proof and still takes a real
verified purge on a fresh Linux runner where `/dev/disk/by-uuid` is unavailable.

An **overridden** root whose physical identity is unavailable **fails closed**: it is
`.unprobeable`, leave/reset may continue only on a verified v49 obligation, and the surfaced error
says cleanup remains pending.

Accepted residual, unchanged: a bit-identical block-level clone substituted at the same mount path
with recycled `st_dev`, filesystem UUID and mount provenance can pass the proof. The clone's copy
is still destroyed; physical device identity is what binds a later-returning original.

---

## 6. Destination acquisition

### 6.1 The journal

`HydrangeaAcquisitionJournalPhase`
(`Sources/NucleicCore/Hydrangea/HydrangeaProjectMaterialization.swift`) advances **monotonically**:

| Phase | Meaning |
|---|---|
| `staging` | A bare repository is being staged outside the destination namespace. |
| `objectsVerified` | Both lanes' packs indexed and the promised objects proved present, by type. |
| `destinationReserved` | A collision-free destination path is reserved. |
| `renamed` | The staged repository is atomically renamed into the reserved destination. |
| `registered` | The `Project` row has landed. |
| `failed` | Terminal failure; recovery rolls back. |

Crash recovery finishes or rolls back these same phases — the journal is the only authority on what
a half-done acquisition means.

### 6.2 Apply

Both chains are applied on their **separate** writer lanes — project-history and root-snapshot —
oldest to newest, history first. No `git fetch` participates: the pinned closure is self-contained
by construction (§2.4). The three promised root-checkout objects are live-probed as objects of the
expected *type*, not merely for presence.

Branches are installed from `pin.branches` (default first, checked-out branch second when
distinct); `HEAD` lands on `pin.headBranch` at `pin.headTipSHA`.

### 6.3 Root checkout replay

The root snapshot reproduces **staged, unstaged, untracked, renamed, deleted, executable and
symlink** state in the registered root checkout **before an agent starts**. The index tree is
replayed as the index, so a staged hunk arrives staged.

### 6.4 Registration is the commit point

Only after the `Project` row lands does the app call `commitMaterializedTenancy`. Four independent
pieces of durable state then keep the holding ledger at `.materialized`:

- the `HydrangeaMaterializedNamespaceBinding` (`SessionMetadataStore`);
- the applied-pin marker;
- the nonterminal journal;
- the registered `Project` inventory.

### 6.5 Collision, adoption, and identity

`ProjectDescriptor.materializationIdentityMatch` answers `.match`, `.noMatch` or `.conflict`.
A `.match` against an existing holder is an **adoption** — the acquisition is `.held`, not a second
copy. A `.conflict` (same identity coordinates disagreeing) never force-adopts and never overwrites:
it surfaces.

A conflict needs a reason to think the two are the same project: the same project ID, or one
agreeing fact (root commit or normalized remote). Different IDs with **no** agreeing fact are
`.noMatch` however many facts disagree — they are simply different repositories. Until 2026-10-02
that case answered `.conflict`, so any host holding even one other project was barred from tier 2
for every dispatch (the scorer rules a host out when any of its projects conflicts) and its
receiver refused every materialization; a no-remote project then showed "no host can decrypt" and
a cloneable one "will clone".

Destination naming is collision-free by reservation (`HydrangeaMaterializationNaming`), so two
concurrent acquisitions of distinct projects cannot race onto one path.

### 6.6 Idempotent start

An exact retry of an already-applied pin returns `.held` from cache within the dispatch idempotency
window; it does not stage a second repository. The stable acquisition ID is what makes the retry
recognizable.

### 6.7 Clone fallback and URL publication

The fallback is a **sanitized** clone URL, and publication is **network-only**.

The fallback is taken **only by the origin**, by placing the chat on a cloner (§4.1). A destination
whose materialization fails ends the request there, as a terminal failure. The origin demotes that
host (`materializeExcluding`) and reranks. Until 2026-09 the destination instead cloned
`fallbackCloneURL` itself. On a host that could not reach the forge, that turned one materialization
failure into a second, slower clone failure, and the origin sat on "Cloning this project" the whole
time. Current origins leave `fallbackCloneURL` nil; it is still decoded, and ignored, so an older
origin's request stays readable.

`ProjectDescriptor.validatedCloneURL` (`Sources/NucleicProtocol/Sync/TransferMessages.swift`)
rejects: empty values; a leading `-` (argument injection); a **scheme-position, case-insensitive**
`ext::` prefix (`value.lowercased().hasPrefix("ext::")`) — the guard is scoped to the scheme
position precisely so a legitimate path containing those characters elsewhere is not falsely
refused; and any whitespace or control character. It accepts schemes `https`, `ssh`, `git` and
`file` with a `URLComponents` scheme cross-check and a non-empty host (or path, for `file`), and
scp form via `cloneURLScpParts`. IPv6 literal authorities in bracketed URL form are accepted like
any other host.

Published URLs keep host and path (including a valid remote `host:/absolute/path`) but drop URL
credentials and the scp username. Password-shaped scp authorities, `localhost:/...`, `file://`, and
bare local paths are **never** published — a bare local path is deliberately unpublishable.

At the *receiver*, Git's conventional SSH user is restored at the execution boundary:

```swift
/// Restore Git's conventional SSH user at the execution boundary after publication removed it.
public static func receiverCloneURL(_ raw: String) -> String? {
    guard let value = validatedCloneURL(raw) else { return nil }
    if value.range(of: "://") != nil { return value }
    guard let scp = cloneURLScpParts(value) else { return nil }
    return scp.hasExplicitUser ? value : "git@\(value)"
}
```

A userless scp form defaults to `git@`; a URL-form remote is returned unchanged; every refusal is
`nil`, never a best-effort string.

**Loopback fixture boundary.** Routing-only tests use `https://example.invalid/...`. The single
loopback clone-arm test that actually executes `git clone` injects its local bare source **at the
receiver-side fixture boundary**, after the published request has already been recorded and
checked — so no test can make a locally-publishable URL look publishable.

### 6.8 Process-group teardown

Every git child is spawned into **its own process group** — `posix_spawnattr_setpgroup(&attributes, 0)`
before exec (`Sources/NucleicCore/Git/GitRunner.swift`) — so a timeout or cancellation cannot leave
a grandchild holding the staged repository. Teardown is
`signalProcessGroup(pgid, SIGTERM)` → `killGraceNanos = 3_000_000_000` (3 s) →
`signalProcessGroup(pgid, SIGKILL)`, applied uniformly at every timeout and cancellation site.

---

## 7. Retention, cap accounting, eviction

`HydrangeaHoldingReason.materialized` (`Sources/NucleicCore/Hydrangea/HydrangeaHoldingLedger.swift`)
is an **assigned** reason:

- it is **cap-exempt** — materialized bytes are this host's own working project, not bytes held for
  a peer, so they do not count against `nucleic.carbon.diskCapGiB`;
- it is **never evicted while bound** — the namespace binding, applied-pin marker, nonterminal
  journal and registered `Project` row each independently keep it bound, and the eviction pass has
  no path that removes a checkout an agent may be running in.

Ordinary retention (HYDRANGEA_SHARDING §7.3) is otherwise unchanged. **Old project-key generations
remain reachable and retained**: a higher generation never removes a lower one, and nothing
garbage-collects an unrevoked old generation. Retiring them is the named follow-up
`HydrangeaProjectKeyGenerationRetirement` ([§11](#11-deferred-work)).

---

## 8. Compatibility and platforms

### 8.1 Platform matrix

| Platform | Producer | Materializer | Project-key custody |
|---|---|---|---|
| macOS | yes | yes | yes (Keychain-backed producer inventory + custody) |
| Linux (`nucleicd`, `.cloud`) | yes | yes, once the canonical bundle has landed in its real `RunnerCredentialVault` | yes (owner-only aggregate, `0600`/`0700`) |
| iOS | no | no | no |
| Windows | no | **no — compiled false** | no (`HydrangeaWindowsProjectKeyCustody`, §11) |

### 8.2 The build gate is gone

The slice-1 staged-rollout build gate — a single file holding one static `isEnabled` — is deleted
from both trees and from the convergence `CORE_FILES` mapping. Linux readiness is **permanent**, not staged: there is no flag to flip, and
§4.3's compile-time branch plus live runtime conjuncts is the whole predicate.

The following staged migrations are **deliberately not flipped** by this work and remain as they
were: `HydrangeaProjectKeyServiceMigration.newServiceActivated`,
`HydrangeaSnapshotRefMigration.dualMaintenanceActivated`,
`HydrangeaScratchIndexMigration.newNameActivated`, `HydrangeaCryptoFloor.raised`,
`HydrangeaStoreLocation.newInstallPathActivated`. (`hydrangeaDispatchPinReadinessChecked` is a
cache, not a rollout gate.)

### 8.3 Wire compatibility

Everything added is additive and decode-defaulted. Old peers degrade cleanly:

- an old host omits `canMaterializeProjects` ⇒ decodes false ⇒ it is never a materializer;
- an old client omits `canReadHydrangeaWriterHeads` ⇒ decodes false ⇒ the host projects its head
  view down to the reader's own lane (§4.4);
- presence fields are omitted when false/empty, so an old peer's card is byte-identical;
- `GitCredentialBundle` is unchanged;
- protocol fixtures stay byte-identical for every previously-pinned vector.

`RunnerCredentialVault.exportPersistedTokens` remains **generic-env-only**: it never exports
project-key material.

---

## 9. Security invariants and failure behavior

These are invariants, not guidelines. A change that violates one is a defect.

1. **Raw key bytes are confined** to custody, escrow, the sealed box, and owner-only files. They
   never enter logs, diagnostics, wire frames, projections, or a general vault read API.
2. **Per-recipient sealing with credential-kind AAD.** Every project-key envelope is sealed to one
   authenticated recipient's advertised key, with the credential-kind raw value bound as AAD.
3. **Only an authenticated, paired `.mac` is a producer.** Recipient eligibility is decided against
   the transport-authenticated device ID and the local pin, never against request content.
4. **`GitCredentialBundle` is unchanged** by this work.
5. **`RunnerCredentialVault.exportPersistedTokens` is generic-env-only.**
6. **Everything fails closed**, and every refusal is logged with **at most** kind, producer prefix,
   UUID, generation, and a typed reason code — never secret bytes, plaintext JSON, ciphertext, or
   file contents. A refusal names the site that refused plus the `#function` of each lifecycle verb
   currently holding the gate, because otherwise "the bundle never arrived" and "the bundle was
   refused while a lifecycle verb held the gate" are the same observation.
7. **Protocol fixtures are byte-identical** for previously-pinned vectors.

### 9.1 Failure behavior

| Failure | Behavior |
|---|---|
| Capture budget exhausted | No pin, no head for that fingerprint. Sanitized clone fallback if publishable, else `captureBudgetExceeded`. |
| Pin absent, incomplete, or not exactly matched | Not a materialization candidate. Fall through to the cloner tier. |
| Key unavailable for any pinned generation | Host is not eligible unless it is a consented paired Mac the origin can deliver to (§5.1.1); `noDecryptingHost` when no other host is. |
| Delivered key won't open, names another project, or conflicts in custody | Terminal on the destination; the origin demotes it and reranks. |
| Materialization fails on the destination | Terminal; never a destination-side clone. The origin demotes the host below every cloner and reranks (§6.7). |
| Custody read fails | Typed `HydrangeaKeyReadDiagnostic.Reason`; capability and decryptable-pair advertisement both go false; coalesced retry stays armed. |
| Directory lock unsupported on this platform | `unsupportedSingleDaemonFallback(canonicalDirectory:errno:)`, reported **once** per canonical directory; single-daemon operation proceeds. |
| Directory identity changes mid-read | `directoryIdentityChanged`; the read fails rather than returning a value from the substituted directory. |
| Key file unsafe (mode, owner, type, symlink, inode mismatch) | `unsafeKeyFile`; nothing is read. |
| Key file wrong length | `malformedKeyFile`. |
| Suppression marker unreadable | `suppressionUnreadable`; never interpreted as "nothing suppressed." |
| Custody read fails for a reason this slice does not name | `unclassified`. The default branch names the gap rather than borrowing `suppressionUnreadable`, so no operator is sent after a suppression that never happened. |
| Bundle-store read cannot take the directory lock, no project in hand | Fails closed (nil/`[]`/`[:]`) **and** logs `hydrangea: project-key-store-read-lock-unavailable role=… errno=…` once per `(role, errno)` per process; an unlockable store never reads as an empty one. |
| Tombstone-intent persistence fails | **No key material is purged.** The v52 intent must be durable before anything drains. |
| v52 ledger commit fails after purge | The intent row survives; startup replays it. Materialization stays closed. |
| Overridden root, physical identity unavailable | `.unprobeable`; purge fails closed; leave/reset continues only on a verified v49 obligation, with the error surfaced. |
| Journal phase boundary sees a closed lease | Protocol **transient** refusal, so the origin retries another host. |
| Git child times out | Its whole process group gets SIGTERM, 3 s, then SIGKILL. |
| Create/start ambiguous twice | The job parks **on that assignment** (sticky), rather than duplicating onto another host. |

### 9.2 The v52 tombstone-intent state machine

GRDB migration `v52-project-key-tombstone-retry` adds one strict singleton table
(`Sources/NucleicCore/Persistence/GRDBMetadataStore.swift`):

```sql
CREATE TABLE hydrangea_project_key_tombstone_retry (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  kind TEXT NOT NULL,
  deleted_at REAL NOT NULL,
  origin_device_id TEXT NOT NULL
);
```

Absence is the clean state. Its accessors are
`SessionMetadataStore.pendingProjectKeyCredentialTombstone()` /
`setPendingProjectKeyCredentialTombstone(_:)`, and violations throw
`ProjectKeyTombstoneRetryPersistenceError.{malformedState, unexpectedKind, verificationFailed}`.

Order of operations, in `AppStore`:

1. **Persist before drain.** The intent is written and **read back and verified**, setting
   `projectKeyTombstonePersistencePending` and `projectKeyQuarantineActive`, publishing empty
   presence, and only then draining leases. **On persist failure no key material is purged.**
2. **Keep across purge and ledger.** The intent survives the physical purge and the node-owned
   tombstone-ledger commit — it is exactly the crash window between gate closure, purge, and ledger
   that it exists to cover.
3. **Clear only after read-back.** The row is cleared only once the node ledger tombstone is read
   back and *covers* the intent: `CredentialTombstone.merged(recorded, projectIntent) == recorded`,
   `custodyCleanupComplete = custodyState == .none || custodyState == .startupLatched`, and
   `cleanupComplete = !projectKeyMaterialCleanupPending && unresolvedProjectKeySlots.isEmpty &&
   custodyCleanupComplete && projectKeyCleanupFailure == nil`. Clearing is itself
   `setPendingProjectKeyCredentialTombstone(nil)` plus a nil read-back verify.
4. **Startup reads it first**, before any absent-runtime shortcut, and keeps custody latched and
   admission closed until it clears.

---

## 10. Operations, diagnostics, tests

### 10.1 What an operator sees

- **Presence:** `canMaterializeProjects` and the sorted `decryptableProjectKeyGenerations` pairs on
  the runner card; both vanish the moment the predicate goes false.
- **Dispatch:** the queue's phase vocabulary (`.capturing`, `.materializing`, `.cloning`,
  `.starting`, `.waiting`) and the acquisition result (`.held` / `.materialized` / `.cloned`).
- **Refusals:** one typed unavailable reason per parked job (§4.6).
- **Placement:** `dispatch: materializer tier missed …`, naming each host's failed gates (§4.1), and
  the key-delivery lines `sealed project keys for materialization` /
  `installed delivered project keys` in the dispatch diagnostics.
- **Custody:** `hydrangea: project-key-read-failed project=… generation=… reason=…`, plus the
  once-only `unsupportedSingleDaemonFallback` line per canonical directory.
- **Lifecycle:** a stable reason code naming the refusing site plus the `#function` of every
  lifecycle verb holding the gate.

There is **no progress bar and no progress wire frame** (§1.3).

### 10.2 Test strategy

- **Wire:** pin/head/capability round-trips in both dialects and both trees; absent-decodes-false
  for `canMaterializeProjects` and `canReadHydrangeaWriterHeads`; true-only presence encoding;
  previously-pinned fixtures unchanged.
- **Producer:** budget breach in each dimension; `maxTraversedObjects` charging one unit per
  traversal (two refs over one object ⇒ two units); atomic two-head publication; self-contained
  closure with no origin negative; shallow/partial/LFS excluded.
- **Custody:** every `HydrangeaKeyReadDiagnostic.Reason`; symlinked and mode-wrong key files;
  directory substituted between the pre- and post-checks; short and long key files; lock ordering;
  the once-only fallback diagnostic.
- **Lifecycle:** v52 persist-before-drain, survival across purge and ledger, clear-only-after
  read-back, and the strict-singleton violations.
- **Storage:** Linux `/dev/disk/by-id` alias priority and exact partition match; Darwin media UUID;
  overridden-root-unprobeable fails closed; default root purges without physical identity.
- **Destination:** each journal phase and its crash recovery; collision reservation; identity
  `.match` / `.noMatch` / `.conflict`; root-checkout replay of staged/unstaged/untracked/renamed/
  deleted/exec/symlink state; idempotent retry ⇒ `.held`.
- **Clone URLs:** sanitization and refusal table, scheme-position `ext::` (including mixed case),
  IPv6 authorities, receiver `git@` defaulting, and the loopback injection confined to the
  receiver-side fixture boundary.
- **GitRunner:** process-group teardown — the grandchild dies with the group at SIGTERM, and the
  3 s grace is honoured before SIGKILL.
- **Test infrastructure:** `SerializedHydrangeaNodeOverrideTrait`
  (`Tests/NucleicCoreTests/Support.swift`) is a FIFO gate trait — suites that install node
  overrides serialize through it and `clearOverrides()` on exit, so a parallel suite cannot observe
  another's override.

---

## 11. Deferred work

Named, deliberately not built, and not a gap in what shipped.

| Name | What it is | Why deferred |
|---|---|---|
| `HydrangeaProjectKeyRotationTransaction` | The fleet-wide rotation: provision the new generation everywhere, advance the active generation only after acknowledgements, then revoke, then garbage-collect the old generation. | The bundle/generation/revocation substrate is what shipped. The transaction is a distributed commit protocol with its own failure model; a live revoke before every protected shard is re-keyed is already an illegal operation, and nothing depends on rotation existing. |
| `HydrangeaProjectKeyGenerationRetirement` | Retiring and collecting old generations that remain reachable and retained today (§7). | Retention is safe and correct without it; retirement is only reclaimable space, and it cannot be designed independently of the rotation transaction above. |
| `HydrangeaWindowsProjectKeyCustody` | Custody (directory locks, descriptor-bound IO, owner-only files) on Windows. | Windows has no advisory directory lock here (`unavailable(path:errno: -1)`) and no owner-only file semantics to bind against. Materialization is compiled **false** there rather than approximated. |
| `HydrangeaTransferMaterializationIntegration` | Letting session transfer and rebalance use a materialization pin instead of requiring a holder. | Explicit owner decision: session transfer is unchanged by this work. Rebalance and transfer stay holder-only. |
| `HydrangeaMaterializationProgressWire` | A progress `HostMsg` for capture/apply. | Explicit owner decision: no progress verb was added. The queue's phase vocabulary plus local diagnostics is the observable surface. |
| `HydrangeaMaterializationStagingSweep` | Sweep `tmp_pack_*` leftovers during materialization staging teardown, or document the cleanup contract. | The 250 ms cancellation grace can return before temporary pack artifacts are removed. |
| `HydrangeaGitChildReaper` | Replace one waiter thread per git child with a single kqueue/signalfd reaper while preserving the `WNOWAIT`-then-deferred-`waitpid` split. | The current per-child waiter is correct but does not scale as the number of concurrent git children grows. |
| `HydrangeaDarwinParallelSuiteRerun` | Re-run the parallel full Darwin test suite and record its result. | The suite could not be re-run for this slice because the host disk was full. |
