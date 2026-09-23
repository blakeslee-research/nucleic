# Hydrangea materialization — slice 1 implementation contract

This is the binding contract for the three slice-1 workers that follow the additive protocol/store-foundation change. Read this file first, then read `SCRATCH-hydrangea-materialize-design.md` Executive summary, B.2, B.4, F.2, F.3, G.1, G.3, H.1, H.2, and Review findings 3–8, 12, and 17. Re-verify all cited seams before editing; line numbers below are from the tree after the foundation declarations landed.

The invariant is one shared `projectUUID` namespace with independent project-content writer lanes. There is no cross-writer “newest” head and no wall-clock conflict resolution. Within one lane only, `(ownerGeneration, snapshotSeq)` is monotonic; equal position with a different manifest ID is a conflict. The lock stream remains single-authority.

## Foundation declarations and wire freeze

The following declarations are already landed in both trees. They are frozen inputs to the next three tasks; copy/use them exactly and do not rename, reshape, or relocate them.

`HydrangeaHead` has these exact additive fields and initializer tail:

```swift
    /// Stable producer lane for project-scoped content. Absent on legacy and single-authority
    /// heads; omitted from both JSON and CBOR when nil.
    public let ownerDeviceID: String?
    /// Project-key generation needed to open this head. Absent means generation 1.
    public let keyGeneration: UInt64?

        retention: HydrangeaHeadRetention? = nil,
        ownerDeviceID: String? = nil, keyGeneration: UInt64? = nil
```

Its coding keys are exactly `ownerDeviceID` and `keyGeneration`; decoding uses `decodeIfPresent`, and synthesized encoding omits both when nil in JSON and CBOR. `nil` key generation means generation 1.

`WireClientCapabilities` has this exact additive field and final initializer parameter:

```swift
    /// Whether this client can receive more than one writer-discriminated project-content head
    /// for a bare stream key. Omitted means `false` for mixed-version serving.
    public let canReadHydrangeaWriterHeads: Bool

        canReadHydrangeaWriterHeads: Bool = false
```

The key is `canReadHydrangeaWriterHeads`; absence decodes as false, and the custom encoder emits it only when true.

`HydrangeaManifest` has this exact additive field and final initializer parameter:

```swift
    /// Project-key generation used to seal this manifest. Absent means generation 1.
    public var keyGeneration: UInt64?

        keyGeneration: UInt64? = nil
```

Synthesized `Codable` therefore uses `encodeIfPresent`. `head(manifestID:)` copies both `ownerDeviceID` and `keyGeneration` into the head. The frozen legacy canonical hashes remain:

```text
full    3caf4bf01a7eb0bcf3cd0335d007eb45e56a07d766982fef6d33063015f0cc13
minimal aab326c8532a010dd46c769c043971a5ebb94dcbe8076cd923b02b1298dafe71
gen-7   779a454271eae348527218d36e78516675e6b3edc1128d4f6e419d21cc788805
```

The two new store declarations are verbatim:

```swift
/// Durable/index key for one locally held head. Only project-scoped content streams have an
/// independent lane per writer; every session-scoped stream and the lock stream remain singular.
public struct HydrangeaStoredHeadKey: Hashable, Codable, Sendable {
    public let streamKey: HydrangeaStreamKey
    public let writerDeviceID: String?

    public init(streamKey: HydrangeaStreamKey, writerDeviceID: String? = nil) {
        self.streamKey = streamKey
        self.writerDeviceID = Self.isWriterDiscriminated(streamKey) ? writerDeviceID : nil
    }

    public init(head: HydrangeaHead) {
        self.init(streamKey: head.key, writerDeviceID: head.ownerDeviceID)
    }

    public static func isWriterDiscriminated(_ streamKey: HydrangeaStreamKey) -> Bool {
        streamKey.sessionID == nil
            && (streamKey.stream == .history || streamKey.stream == .worktreeSnapshot)
    }
}

/// Persisted writer epoch for one `(projectUUID, writerDeviceID)` lane. Records live together in
/// `writer-epochs.json` under the project directory; `updatedAtMs` is a durable mutation marker,
/// never an ordering clock for heads.
public struct HydrangeaWriterEpochRecord: Hashable, Codable, Sendable {
    public static let fileName = "writer-epochs.json"

    public let projectUUID: UUID
    public let writerDeviceID: String
    public let ownerGeneration: UInt64
    public let updatedAtMs: UInt64

    public init(
        projectUUID: UUID, writerDeviceID: String, ownerGeneration: UInt64, updatedAtMs: UInt64
    ) {
        self.projectUUID = projectUUID
        self.writerDeviceID = writerDeviceID
        self.ownerGeneration = ownerGeneration
        self.updatedAtMs = updatedAtMs
    }
}
```

Do not touch the frozen literals `"worktreeSnapshot"`, `"history"`, `"nativeTranscript"`, `"lock"`, `"gitPack"`, `"jsonlSegment"`, `"lockEvent"`, `"nucleic.runner.presence.v1"`, `"nucleic.carbon.projectKey"`, `"nucleic.hydrangea.projectKey"`, `refs/nucleic/carbon/`, `refs/nucleic/hydrangea/`, `"canServeCarbon"`, `"canServeHydrangea"`, `"covalenceOriginDeviceID"`, or `"carbonOriginDeviceID"`. Also freeze the newly landed keys `"ownerDeviceID"`, `"keyGeneration"`, `"canReadHydrangeaWriterHeads"`, and file name `"writer-epochs.json"`. Do not introduce or rename the later-slice literals `"hydrangea-project-key-bundle"`, `"full"`, `"selfContainedDelta"`, `"materialized"`, `"held"`, `"cloned"`, `"capturing"`, `"materializing"`, `"cloning"`, `"starting"`, `"waiting"`, or `"root-checkout"` in these tasks. Never regenerate `fixtures/protocol-abi/v1`.

## Frozen cross-worker public interfaces

The store worker owns and lands these final APIs before either consumer is merged:

```swift
public func writerHeads(projectUUID: UUID) -> [HydrangeaStoredHeadKey: HydrangeaHead]
public func strictWriterHeads(projectUUID: UUID) throws -> [HydrangeaStoredHeadKey: HydrangeaHead]
public func writerHeadsDigest(
    of heads: [HydrangeaStoredHeadKey: HydrangeaHead]
) throws -> String

public func writerEpoch(
    projectUUID: UUID, writerDeviceID: String
) throws -> HydrangeaWriterEpochRecord?
public func ensureWriterEpoch(
    projectUUID: UUID, writerDeviceID: String, atLeast ownerGeneration: UInt64 = 1,
    updatedAtMs: UInt64
) throws -> HydrangeaWriterEpochRecord
public func incrementWriterEpoch(
    projectUUID: UUID, writerDeviceID: String, updatedAtMs: UInt64
) throws -> HydrangeaWriterEpochRecord
```

Keep these existing APIs source-compatible:

```swift
public func heads(projectUUID: UUID) -> [HydrangeaStreamKey: HydrangeaHead]
public func strictHeads(projectUUID: UUID) throws -> [HydrangeaStreamKey: HydrangeaHead]
public func headsDigest(project: UUID) throws -> String
public func headsDigest(of heads: [HydrangeaStreamKey: HydrangeaHead]) throws -> String
public func advanceHead(_ head: HydrangeaHead) throws
public func advanceHeadWithRetention(
    _ head: HydrangeaHead
) throws -> HydrangeaRetentionStreamLedger
```

The legacy `heads`/`strictHeads` projection includes every non-writer-discriminated entry. It includes a writer-discriminated bare key only when exactly one lane exists for that bare key; if two or more lanes exist, omit that bare key. It must never pick a lexicographic, highest-generation, newest-time, local, or otherwise arbitrary winner. `headsDigest(project:)` digests the canonical writer map. The legacy `headsDigest(of:)` remains only for source compatibility; new durability and eviction code uses `writerHeadsDigest(of:)`.

The coordinator worker lands this additive API and keeps the old project-level confirmation method as a conservative compatibility wrapper (its result is the peers that confirm every live lane, never a union):

```swift
public func confirmedHoldersByLane(
    projectUUID: UUID,
    heads: [HydrangeaStoredHeadKey: HydrangeaHead],
    among candidates: Set<String>,
    deadline: TimeInterval = 3
) async -> [HydrangeaStoredHeadKey: Set<String>]

public func peerWriterHeadState() -> [String: [HydrangeaStoredHeadKey: HydrangeaHead]]
```

Change the return keys of these existing diagnostics to their final forms; the fence/service worker consumes them only after the coordinator task lands:

```swift
public func chainsAwaitingDirectLink() -> Set<HydrangeaStoredHeadKey>
public func chainsDeclinedNotAssigned() -> Set<HydrangeaStoredHeadKey>
public func chainsAwaitingDiskBudget() -> [HydrangeaStoredHeadKey: HydrangeaDiskCapDeferral]
public func chainsDeferredBulk() -> Set<HydrangeaStoredHeadKey>
public func chainsDeferredLedgerWrite() -> Set<HydrangeaStoredHeadKey>
public func retainedRootBlocks() -> [HydrangeaStoredHeadKey: RetainedRootBlock]
```

Preserve `peerHeadState() -> [String: [HydrangeaStreamKey: HydrangeaHead]]` as the same non-arbitrary compatibility projection defined for store heads. `durability(of:replicaSet:)` keeps its public signature but derives `HydrangeaStoredHeadKey(head:)` internally.

The service keeps its existing public snapshot signature:

```swift
public func headsSnapshot(projectUUID: UUID?) async -> [HydrangeaHead]
```

It now returns every canonical writer head. Per-client down-projection belongs in `ConnectionHandler` because only the connection knows the authenticated reader identity and negotiated receive bit.

## Worker 1 — store, persistence, migration, GC, and retention

### Owned regions

Edit `Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift` and its `hydrangea/Sources/HydrangeaCore` twin only in these named regions, plus the corresponding tests: stored maps and Heads APIs (currently lines 84 and 196–315), GC root collection/planning (roughly 507–545 and the full-mode call near 863), digest/strict access (1094–1113), head persistence (1765–1855), retention transactions/folding (2041–2216), adoption (2274–2320), full-mode lifecycle (2663–2732), and retention-ledger declarations/normalization (2883–2995). The coordinator and service workers do not edit this file.

### Required conversion

Convert every durable/internal head index, cache, decoder result, encoder input, sort tie-break, digest tuple, GC source, retention fold, and adoption map from `HydrangeaStreamKey` to `HydrangeaStoredHeadKey`. In particular, this includes `headsCache`, `loadHeads`, `loadHeadsStrict`, `decodeHeads`, `garbageCollectionHeads`, `encodedHeads`, `persistHeads`, `canonicalHeadsDigest`, `commitRetentionTransaction`, `foldedRetentionLedger`, `adoptedRetentionLedger`, and every `[head.key]` lookup in those paths. `advanceHead` and `advanceHeadWithRetention` keep their signatures but compare/replace only `HydrangeaStoredHeadKey(head:)`. Equal position/different manifest in one stored lane is a conflict/stale error; another writer lane is never the previous head. Any reconstructed `HydrangeaHead` in retention folding must copy `ownerDeviceID` and `keyGeneration`.

Canonical ordering is `projectUUID`, stream raw value, nil session before nonnil session, session string, nil writer before nonnil writer, writer string, then manifest ID. The digest tuple includes the complete stored key plus the head position/identity/retention; two writer lanes must never hash like one legacy lane.

Retention pages become writer-discriminated without breaking legacy bytes. Add an optional final `writerDeviceID: String? = nil` to `HydrangeaRetentionStreamLedger`, omit it when nil, and add:

```swift
public var storedHeadKey: HydrangeaStoredHeadKey {
    HydrangeaStoredHeadKey(streamKey: key, writerDeviceID: writerDeviceID)
}
```

Internally key pages by `storedHeadKey`; normalized ordering includes the writer discriminator. New project-content assertions write the named writer. Old session/lock pages retain nil and unchanged encoding. Ledger lookup, upsert, validation, checkpoint retirement, adoption, and advertised-root reconciliation must all use the stored key. A page can be matched to a legacy head only after the head's writer migration succeeds.

### Lazy atomic `heads.json` migration

Implement G.3 as one strict transaction, not opportunistic per-entry repair:

1. Decode and validate the entire head array, project UUIDs, field domains, and duplicates before publishing a cache value.
2. Non-discriminated streams canonicalize to a nil writer. A discriminated head with nonnil `ownerDeviceID` uses that named lane.
3. For a legacy discriminated head with nil owner and an available project key, open the referenced manifest, validate blob ID and project/stream/session/generation/sequence, derive `manifest.ownerDeviceID`, and require normalized `(manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1)`. Enrich the migrated head with the proven owner and manifest key generation.
4. If the key is unavailable, retain it in the explicit unknown-writer lane (`writerDeviceID == nil`). This lane remains a separately rooted fact and is never merged into or allowed to overwrite a named lane.
5. Two entries resolving to the same stored key, two unresolved legacy entries for one bare discriminated key, owner/key-generation mismatch, a corrupt manifest, or a linked retention page that cannot be disambiguated makes the whole file unreadable for mutation and GC. Do not cache a partial result.
6. Rewrite only after the entire heads file and every linked retention page validate. Use the existing atomic write helpers and ledger-first/head-second additive ordering so a crash can only over-pin. Publish both caches only after both durable writes complete. A keyless read may return the validated unknown lane in `writerHeads`; it must not rewrite merely to normalize formatting.

Every GC mode starts from all values of the canonical writer map plus every active/unknown retention root and walks all manifest parents. Shared blobs are marked once. Any unreadable writer discriminator, head file, manifest needed for migration, or retention page blocks deletion; it is an extra root/permission denial, never a deletion license. Peer inventory is irrelevant to local GC roots.

Add `case projectRootSnapshot` to `HydrangeaGCFullModePolicy.Lifecycle`. Add a stored-key-aware classifier: `(worktreeSnapshot, sessionID: nil)` is `.projectRootSnapshot` while the Project row or namespace binding is live; if project lifecycle is archived/unknown, return that conservative project lifecycle instead. It gets checkpoint retention K = 8 and is eligible for retirement only under this explicit case. Project history remains fully retained while its Project/binding is live and never pages to K. Session and transcript lifecycle behavior is unchanged.

Persist writer epochs as a sorted JSON array at `<project directory>/writer-epochs.json`, atomically. Strictly validate project UUID, nonempty unique writer IDs, `ownerGeneration >= 1`, and addition overflow. Missing file means no record. `ensureWriterEpoch` creates generation 1 or raises to `atLeast`, never decrements; `incrementWriterEpoch` atomically increments that one writer only; both update `updatedAtMs`. `updatedAtMs` is diagnostics/recovery metadata, never head ordering.

### Store tests and commands

In `Tests/NucleicHydrangeaTests/HydrangeaShardStoreTests.swift` and its twin, add cases at the current head/GC seams (design H.2 cites 137–198 and 1427–1452) and retention seams (1497–1574): two writers survive under one bare key; advances are monotonic per lane; equal-position/different-manifest conflicts only within a lane; legacy named migration is atomic; keyless legacy is an unknown extra root; ambiguous/corrupt migration blocks advance and GC without rewriting; all lanes and all parent closures are roots; shared objects survive; retention pages discriminate writers; K/checkpoint retirement cannot cross lanes; nil-session root lifecycle is `projectRootSnapshot`; legacy single-lane bytes/projection still work; epochs create/resume/increment per writer and reject corrupt/duplicate/overflow records.

Run in a scratch Linux container:

```sh
swift build --package-path hydrangea
swift test --package-path hydrangea --filter HydrangeaShardStoreTests
swift build --target NucleicProtocol --target NucleicCore
swift test --filter HydrangeaShardStoreTests
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
```

## Worker 2 — coordinator lane isolation and selection

### Owned regions

Edit `Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift` and its twin only in: state declarations (currently 144–171), holder confirmation/durability/diagnostics (250–443), peer replacement/conflicts and in-flight sync (449–530), owner/segment preflight (710–810), restore/backfill selection including `ensureProjectCurrentWithActivity` (1141–1375), and candidate claiming (1532–1546). Edit only `HydrangeaSyncCoordinatorTests.swift` and its twin. Do not edit ShardStore, LockFence, Service, policy, eviction, PeerClient, or ConnectionHandler.

Convert peer project maps, conflict sets, `inFlight`, verified-owner cache, direct/disk/bulk/ledger deferrals, retained-root blocks, selected heads, backfill candidate maps, closure maps, and candidate-claim lookups to `HydrangeaStoredHeadKey`. Derive the key once with `HydrangeaStoredHeadKey(head:)`; never index a writer-bearing head through `head.key`. Peer replacement detects duplicates and equal-position/different-manifest conflicts per stored lane. `replaceAllPeerHeads` replaces only that peer's reported inventory: omission/staleness can remove or lower that peer claim, but it never calls a store retraction, replaces a locally stored lane, authorizes GC, or causes a local monotonic regression.

`preflightOwner` is cached by stored key, not bare stream. It must open the target manifest and require:

- exact project, stream, and session;
- exact owner generation and snapshot sequence;
- `manifest.ownerDeviceID == head.ownerDeviceID == storedKey.writerDeviceID` for a named writer lane;
- normalized `(manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1)`; and
- for every walked parent, the same project/stream/session, owner device, and normalized key generation, with strictly decreasing within-lane position.

A legacy nil writer may map to the authenticated sender only after this manifest proof; it may not poison a named-lane cache. Any mismatch makes that chain unavailable/quarantined, not a fallback to another writer.

Durability and honest-holder claims are exact-lane facts. `confirmedHoldersByLane` may fetch one array per peer, but it returns confirmation separately for each requested stored key and exact head identity/at-or-past same-lane position. Suppressed legacy advertisements never count for named lanes. Candidate ranking claims only `candidate.heads[HydrangeaStoredHeadKey(head:)]`; a peer that claims another writer or a conflicted lane ranks as a non-claiming fallback.

Placement is evaluated per `(projectUUID, writerDeviceID)` through `HydrangeaStoragePolicy.replicaSet(projectUUID:ownerDeviceID:)`. The project hold is the union of obligations, but durability and deferral state remain per lane. There is no cross-writer comparison. Non-discriminated session/lock streams retain their nil-writer singleton semantics.

`ensureProjectCurrentWithActivity` selects a current head independently for every stored key. Exact-pinned acquisition must retain the requested writer and manifest and never substitute another writer's higher tuple. When choosing the generic session restore locator, filter to `stream == .worktreeSnapshot && sessionID != nil`; `(worktreeSnapshot, nil)` can be backfilled but is never the generic newest-session restore key.

### Coordinator tests and commands

In both `HydrangeaSyncCoordinatorTests.swift` files add: two writers under one bare key are independently observed/fetched/adopted; per-lane equal-position conflict; stale lower re-advertisement and replacement omission alter only peer inventory; local lanes never regress/unroot; a cache first populated by writer A cannot authorize writer B; target and every parent reject owner or normalized key-generation mismatch; exact pin never substitutes the other writer; in-flight and every deferral map allow both lanes simultaneously; durability/confirmation is per lane; candidate claiming is exact-lane; cancellation/corruption retry stays lane-local; nil-session root is excluded from generic session restore selection.

Run in a scratch Linux container:

```sh
swift build --package-path hydrangea
swift test --package-path hydrangea --filter HydrangeaSyncCoordinatorTests
swift build --target NucleicProtocol --target NucleicCore
swift test --filter HydrangeaSyncCoordinatorTests
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
```

## Worker 3 — fence, service epochs, serving, policy, and eviction

### Owned regions

Edit paired `HydrangeaLockFence.swift` only in `chainHeld`; paired `HydrangeaService.swift` only in project-content generation/recovery/production, eviction confirmation, and `headsSnapshot`; paired `HydrangeaStoragePolicy.swift` in verified-owner/placement aggregation; paired `HydrangeaEvictionPlanner.swift` in `Candidate` and `evaluate`; paired `HydrangeaHoldingLedger.swift` only where existing `.owner` semantics/comments must say writer ownership. Edit paired `PeerClient.swift` only in `Config.clientCaps`; edit paired `ConnectionHandler.swift` only in per-connection capability state, Hello ingest, and Hydrangea heads serving. These function boundaries are disjoint from Workers 1 and 2. Do not add slice-2/3 DTOs or persistence.

`HydrangeaLockFence.chainHeld` looks up `HydrangeaStoredHeadKey(head:)` in `strictWriterHeads`, requires that exact writer/key-generation lane, and accepts at-or-past `(ownerGeneration, snapshotSeq)` only within it. A foreign writer never releases the fence. The embedded project-history pin becomes writer-aware; the lock stream itself remains single-authority. Do not proxy a writer-bearing release to an authority that cannot receive writer heads; keep it fenced until an upgraded authority is available.

**Amendment (mixed-version releases).** A required head that names *no* writer — `head.ownerDeviceID == nil`, which is exactly what a peer predating writer discrimination sends — must not be keyed as `(streamKey, nil)`. No named lane carries that stored key, so the lookup could never match, the release could never be satisfied, and the lock parked in `releasing` permanently. Resolve a nil-writer required head the one non-arbitrary way `HydrangeaShardStore.legacyProjection` already resolves a bare key: it names a lane only when the project holds **exactly one** lane for that stream key. With two or more lanes there is no winner to pick and the fence still refuses, unchanged. Everything after the lookup is unchanged for both paths — equal normalized `keyGeneration`, and at-or-past `(ownerGeneration, snapshotSeq)` inside that single lane only. A head that *does* name a writer keeps the strict exact-lane lookup; the legacy path never relaxes it.

Remove the service's project-content dependence on the constant generation 1. Session and lock authority behavior stays unchanged. For project-scoped history and nil-session worktree snapshots, resolve the stable local device ID and use the store's per-writer epoch:

1. Resume the exact local writer lane and `ensureWriterEpoch(atLeast:)` from that lane's generation.
2. After local loss, first backfill/recover that exact writer lane from capable peers. Never compare against another writer's generation.
3. Only when the local writer lane is known to have existed but cannot be recovered, call `incrementWriterEpoch` atomically for that writer. A mere first capture creates generation 1; transient fetch failure must not increment.
4. After an increment, the next project history and project-root snapshot are parentless complete checkpoints before either head is advertised. Never attach a new epoch to an old-epoch parent.

`headsSnapshot(projectUUID:)` returns all `writerHeads` values in canonical stored-key order. `PeerClient.Config.clientCaps` sets `canReadHydrangeaWriterHeads: true`. `ConnectionHandler` records `hello.clientCaps?.canReadHydrangeaWriterHeads ?? false` in per-connection state.

On `fetchHydrangeaHeads`, an upgraded reader gets every writer-discriminated head. A legacy reader gets all non-discriminated heads with the new optional fields stripped, plus only the discriminated lane whose manifest-proven `ownerDeviceID` equals the authenticated connection `deviceID`, also stripped. Omit foreign and unknown-writer project-content lanes; if the reader-owned lane is not uniquely proven, omit it. Never choose an arbitrary/highest foreign lane. Filtering must also apply to unsolicited/broadcast head serving, not only fetch replies. Legacy acknowledgements never count as named-lane replicas. Preserve `retention` and `keyMissing` when copying/stripping a head.

Storage policy treats each verified manifest owner as a writer device and computes `replicaSet(projectUUID:ownerDeviceID:)` separately. `noteVerifiedOwner` is called only after manifest proof. Project `holdDecision` and `replicaSet(projectUUID:)` remain conservative unions; unknown ownership/roster stays unknown.

Add this final optional field to `HydrangeaEvictionPlanner.Candidate`, at the end of its initializer with a default, while retaining the existing `replicaSet` compatibility field:

```swift
public let replicaSetsByLane: [HydrangeaStoredHeadKey: Set<String>]?

    replicaSetsByLane: [HydrangeaStoredHeadKey: Set<String>]? = nil
```

**Amendment (compatibility field, and the verdict shape).** "Retaining `replicaSet`" cannot mean retaining it as an *input*: a caller that populates only the aggregate would then be silently accepted, and the aggregate is precisely the union this section goes on to forbid. So `replicaSet` is retained as a `@available(*, deprecated)` **computed, read-only** property derived from `replicaSetsByLane`, `replicaSetsByLane:` becomes a **required** initializer parameter, and `replicaSet:` is removed from the initializer — a replicaSet-only call site fails to compile rather than failing open at runtime. It is deliberately not an `assertionFailure`: a debug trap would crash the daemon on a path whose whole design is fail-closed-never-crash, and a release build would still take the bad input. The union survives only under the name `laneReplicaSetSupersetForDiagnostics`, documented as a log label that `evaluate` never reads.

Because "requires the policy threshold for every live lane" cannot be expressed by a single aggregate either, the candidate verdict carries one requirement per lane rather than one count plus one peer set:

```swift
public struct HydrangeaEvictionLaneRequirement: Sendable, Equatable {
    public let required: Int
    public let confirmationCandidates: Set<String>
}

case candidate(
    lanes: [HydrangeaStoredHeadKey: HydrangeaEvictionLaneRequirement],
    reason: HydrangeaEvictionCandidateReason)
```

Each lane's `required` is `min(2, laneSet.count)` over that lane's own placement set, and its `confirmationCandidates` are that lane's set unioned with the project's verified owners, intersected with connected peers, minus self. Callers may union the `confirmationCandidates` across lanes to address a single confirmation round-trip — that is a poll list, not a decision — but every reply must still be counted lane by lane against that lane's own `required`. A missing lane entry is unknown placement and keeps the project.

New service code always supplies an entry for every live canonical lane. Whole-project eviction is ineligible if heads are unreadable, a writer is unknown, the map is nil/incomplete, any live lane has an unknown/empty replica set, or self is assigned in any lane. Confirmation uses `confirmedHoldersByLane` and requires the policy threshold for every live lane; unioning peer IDs before testing is forbidden. The existing digest used for the eviction transaction is the writer-head digest.

`materialized` holding reason, materialized-namespace bindings, tenancy inventory, cap exemption, and their reconciliation rules are slice 3, not slice 1. Do not add that enum case or inventory in this task. In slice 1, `.owner` means “this device owns at least one verified writer lane,” while other writers' replica obligations can still make the aggregate decision `.replica`/`.pinned`; keep existing ledger values byte-compatible.

### Carried forward out of slice 1

Recorded here so they are not lost between slices, and so a later reviewer does not read their absence as an oversight. None of the three is implemented in slice 1.

**Deferred to slice 3 — the no-proxy-to-legacy-authority gate.** This section already states the rule ("Do not proxy a writer-bearing release to an authority that cannot receive writer heads; keep it fenced until an upgraded authority is available"), but slice 1 ships no mechanism for it. Enforcing it needs a per-peer record of `canReadHydrangeaWriterHeads` on the *outbound* path plus a fenced-until-upgraded waiter state, and both belong with the slice-3 authority/tenancy work rather than in a fence that currently only reads the local store. Until it lands, a writer-bearing release proxied to an un-upgraded authority is stripped to a bare head on the wire and the authority resolves it by the single-lane rule amended above — correct whenever the project has one lane, and refused rather than mis-resolved when it has two.

**Deferred to slice 2 — the two-head barrier after an epoch increment.** Step 4 above requires that, after `incrementWriterEpoch`, *both* the next project history head and the next project-root snapshot head are parentless complete checkpoints "before either head is advertised". Slice 1 makes each head individually parentless but has no barrier holding the first back until the second exists, so a crash between the two publishes one new-epoch head while the other is still at the old epoch. The barrier is a production/announcement-ordering change in the snapshot pipeline, which is slice 2's region; slice 1 must not reach into it.

**Sanctioned scope expansion — `HydrangeaSnapshotter.latestManifest`.** Making it writer-aware is outside the file list this section names, and is nevertheless correct and required: it feeds the project-content parent chain, and left bare-keyed it would hand a writer its sibling's manifest as a parent, which is exactly the cross-writer "newest" comparison slice 1 exists to remove. Recorded as sanctioned rather than treated as drift.

### Fence/service/serving tests and commands

Mirror all cases into the standalone twin:

- `HydrangeaLockFenceTests.swift`: foreign writer at-or-past does not satisfy a required pin; same writer at-or-past does; key-generation mismatch does not.
- `HydrangeaServiceTests.swift`: own lane resumes its epoch; foreign high generation is ignored; proven own-lane loss increments only own epoch; increment forces parentless publication; restart persists the epoch; `headsSnapshot` contains duplicate bare keys from both writers.
- `HydrangeaStoragePolicyTests.swift`: two writers receive independent replica sets and the aggregate hold is their conservative union.
- `HydrangeaEvictionPlannerTests.swift` and service eviction cases: every live lane needs a complete replica set and sufficient exact confirmations; one durable lane cannot authorize eviction of another; unknown writer/map blocks; writer digest guards the transaction.
- Existing `HydrangeaHoldingLedgerTests.swift`: only update/add writer-owner semantic coverage if needed; do not add `materialized`.
- The existing PeerClient/ConnectionHandler Hydrangea loopback tests (currently `HydrangeaWireLoopbackTests.swift` or the nearest existing paired serving test): Hello sends true; host records true/absent-false; upgraded fetch gets both lanes; legacy fetch gets only its own proven stripped lane and no foreign/unknown lane; broadcast uses the same projection.

Run in a scratch Linux container:

```sh
swift build --package-path hydrangea
swift test --package-path hydrangea --filter 'HydrangeaLockFenceTests|HydrangeaServiceTests|HydrangeaStoragePolicyTests|HydrangeaEvictionPlannerTests|HydrangeaHoldingLedgerTests|HydrangeaWireLoopbackTests'
swift build --target NucleicProtocol --target NucleicCore
swift test --filter 'HydrangeaLockFenceTests|HydrangeaServiceTests|HydrangeaStoragePolicyTests|HydrangeaEvictionPlannerTests|HydrangeaHoldingLedgerTests|HydrangeaWireLoopbackTests'
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
```

## Twin, review, and completion rule

Every production and test edit must be mirrored byte-for-byte into the `hydrangea/` twin in the same task, modulo only module/import renames required by the package split. Do not leave convergence cleanup to another worker. Add tests to existing mapped files where possible; if a new paired file is unavoidable, update `TREE_MAPPINGS`/`EXPECTED_GROUP_COUNTS` and the convergence README count in that same task.

Each worker must inspect its diff for unrelated/sibling edits, run both Linux source trees, and report exact commands. The convergence gate's accepted baseline is exactly five documented drifts: the `WireMessageTests` pair, the `MeshDispatchSyncTests` pair, and unmapped `HydrangeaExpectations`; no new drift is acceptable. Purity must pass. Do not commit.
