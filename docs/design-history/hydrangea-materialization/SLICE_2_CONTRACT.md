# Hydrangea materialization — slice 2 implementation contract

This is the binding contract for the four slice-2 workers. Read this file first. Slice 2 makes project history self-contained and bounded, adds an exact root-checkout capture and pin, and makes Git-pack restore streaming. It does **not** make materialization selectable or send a pin over the wire.

Line numbers below were re-verified in the shared worktree on 2026-09-10 while slice-1 edits were still landing. Use the named declaration or function as the ownership boundary if a sibling edit shifts a line. The current monorepo and standalone seams are paired unless this contract explicitly calls a file monorepo-only.

The invariant is unchanged from slice 1: project-scoped `history` and nil-session `worktreeSnapshot` have independent writer lanes; ordering is only within one `(projectUUID, stream, nil session, writerDeviceID)` lane; and a dispatch capture pins the local writer's exact final manifests. There is no cross-writer winner and no time-based ordering.

## Frozen slice-1 inputs

Slice 2 consumes the slice-1 declarations and APIs exactly as frozen in `SCRATCH-slice1-spec.md:103-162`:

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

public func confirmedHoldersByLane(
    projectUUID: UUID,
    heads: [HydrangeaStoredHeadKey: HydrangeaHead],
    among candidates: Set<String>,
    deadline: TimeInterval = 3
) async -> [HydrangeaStoredHeadKey: Set<String>]

public func peerWriterHeadState() -> [String: [HydrangeaStoredHeadKey: HydrangeaHead]]
```

`HydrangeaStoredHeadKey`, `HydrangeaWriterEpochRecord`, `HydrangeaHead.ownerDeviceID`, `HydrangeaHead.keyGeneration`, and `HydrangeaManifest.keyGeneration` are frozen as specified in `SCRATCH-slice1-spec.md:15-99`. Nil key generation normalizes to generation 1 everywhere. New project-content code must use `strictWriterHeads`; the legacy bare-key projection is never sufficient to find a writer lane.

Slice 1 also owns the explicit `HydrangeaGCFullModePolicy.Lifecycle.projectRootSnapshot`, writer-discriminated retention pages, and K = 8 lifecycle policy (`SCRATCH-slice1-spec.md:187-212`). Slice 2 produces and displays that stream; it does not reopen the store migration or GC-keying work.

The coordinator prerequisite is equally firm: generic restore must choose only `stream == .worktreeSnapshot && sessionID != nil` (`SCRATCH-slice1-spec.md:229-255`). At inspection time the in-flight implementation still filtered only on stream at `Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift:1177-1203` and `hydrangea/Sources/HydrangeaCore/HydrangeaSyncCoordinator.swift:1177-1203`. That is a slice-1 merge gate, not permission for a slice-2 worker to implement a competing fix. Re-run the named slice-1 test before starting Worker 4; if it is still absent, stop on that dependency.

Keep all pre-existing literals byte-for-byte unchanged: `"worktreeSnapshot"`, `"history"`, `"nativeTranscript"`, `"lock"`, `"gitPack"`, `"jsonlSegment"`, `"lockEvent"`, `"nucleic.runner.presence.v1"`, `"nucleic.carbon.projectKey"`, `"nucleic.hydrangea.projectKey"`, `refs/nucleic/carbon/`, `refs/nucleic/hydrangea/`, `"canServeCarbon"`, `"canServeHydrangea"`, `"covalenceOriginDeviceID"`, `"carbonOriginDeviceID"`, `"ownerDeviceID"`, `"keyGeneration"`, `"canReadHydrangeaWriterHeads"`, and `"writer-epochs.json"`. Their re-verified declaration seams are `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift:20-119`, `Sources/NucleicProtocol/Sync/MeshCastChannels.swift:299-306`, `Sources/NucleicProtocol/Sync/WireMessages.swift:465-466`, `Sources/NucleicProtocol/Sync/Dashboard.swift:323-326`, `Sources/NucleicCore/Hydrangea/HydrangeaCrypto.swift:544-545`, and `Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift:623-629`; slice-1's new head/cache literals are frozen by `SCRATCH-slice1-spec.md:15-99,103-162`.

Slice 2 introduces and freezes exactly these semantic strings:

- history coverage values `"full"` and `"selfContainedDelta"`;
- the local anchor component `"root-checkout"`; and
- the reconstructible local cache filename `"history-branch-index.json"`.

`"root-checkout"` is never a `HydrangeaStreamKey.sessionID` and never crosses the wire. The later-slice strings `"hydrangea-project-key-bundle"`, `"materialized"`, `"held"`, `"cloned"`, `"capturing"`, `"materializing"`, `"cloning"`, `"starting"`, and `"waiting"` remain forbidden in slice 2. Never regenerate or overwrite `fixtures/protocol-abi/v1`.

The legacy manifest canonical hashes must remain exactly those frozen by slice 1:

```text
full    3caf4bf01a7eb0bcf3cd0335d007eb45e56a07d766982fef6d33063015f0cc13
minimal aab326c8532a010dd46c769c043971a5ebb94dcbe8076cd923b02b1298dafe71
gen-7   779a454271eae348527218d36e78516675e6b3edc1128d4f6e419d21cc788805
```

The pinned test is `HydrangeaManifestTests.canonicalBytesAreFrozen` at `Tests/NucleicHydrangeaTests/HydrangeaManifestTests.swift:94-108` and `hydrangea/Tests/HydrangeaCoreTests/HydrangeaManifestTests.swift:94-108`; the canonical codec is `Sources/NucleicCore/Hydrangea/HydrangeaManifest.swift:118-148` and its twin at the same lines.

## Frozen slice-2 public declarations

These declarations land before their consumers and are the interface freeze between workers. Do not rename, widen, or move them during implementation.

### History coverage and manifest field

Put the coverage types beside `HydrangeaManifest`, in `NucleicCore/Hydrangea/HydrangeaManifest.swift` and `HydrangeaCore/HydrangeaManifest.swift`. They describe encrypted manifest content, not public sync messages, and no protocol target should depend upward on Core. The insertion seam is the manifest declaration at `Sources/NucleicCore/Hydrangea/HydrangeaManifest.swift:13-47` and `hydrangea/Sources/HydrangeaCore/HydrangeaManifest.swift:13-47`.

```swift
public enum HydrangeaHistoryCoverage: String, Sendable, Codable {
    case full
    case selfContainedDelta
}

public struct HydrangeaHistorySegment: Sendable, Codable, Equatable {
    public let captureID: String
    public let index: UInt32
    public let count: UInt32
    public let coverage: HydrangeaHistoryCoverage

    public init(
        captureID: String, index: UInt32, count: UInt32,
        coverage: HydrangeaHistoryCoverage
    ) {
        self.captureID = captureID
        self.index = index
        self.count = count
        self.coverage = coverage
    }
}
```

Add this stored property to `HydrangeaManifest`:

```swift
    /// Segment metadata for a self-contained project-history capture group. Absent on legacy,
    /// session-history, worktree, transcript, and lock manifests.
    public var historySegment: HydrangeaHistorySegment?
```

Append this exact final initializer parameter after slice 1's `keyGeneration` parameter, and assign it:

```swift
        keyGeneration: UInt64? = nil,
        historySegment: HydrangeaHistorySegment? = nil

        self.historySegment = historySegment
```

The current stored properties and initializer occupy `Sources/NucleicCore/Hydrangea/HydrangeaManifest.swift:47-116` and the identical standalone range. Synthesized `Codable` must use `encodeIfPresent`; do not add a null-valued key or hand-roll an ordering-sensitive encoder. `historySegment == nil` must preserve all three hashes above.

`index` is zero-based. A valid value has a nonempty canonical uppercase UUID string for `captureID`, `count >= 1`, and `index < count`. These validation rules are receiver rules; decoding a value does not itself claim the chain is valid.

### Exact materialization pin vocabulary

Put the following types in `Sources/NucleicProtocol/Sync/HydrangeaMessages.swift` and `hydrangea/Sources/HydrangeaProtocol/Sync/HydrangeaMessages.swift`, immediately after `HydrangeaHead` and before retained-root/fetch vocabulary (`Sources/NucleicProtocol/Sync/HydrangeaMessages.swift:59-132`; standalone same lines):

```swift
public struct HydrangeaPinnedHead: Sendable, Codable, Equatable {
    public let projectUUID: UUID
    public let stream: HydrangeaStreamKind
    public let writerDeviceID: String
    public let manifestID: String
    public let ownerGeneration: UInt64
    public let snapshotSeq: UInt64
    /// Absent means generation 1.
    public let keyGeneration: UInt64?

    public init(
        projectUUID: UUID, stream: HydrangeaStreamKind, writerDeviceID: String,
        manifestID: String, ownerGeneration: UInt64, snapshotSeq: UInt64,
        keyGeneration: UInt64? = nil
    ) {
        self.projectUUID = projectUUID
        self.stream = stream
        self.writerDeviceID = writerDeviceID
        self.manifestID = manifestID
        self.ownerGeneration = ownerGeneration
        self.snapshotSeq = snapshotSeq
        self.keyGeneration = keyGeneration
    }
}

public struct HydrangeaPinnedBranch: Sendable, Codable, Equatable {
    /// Full `refs/heads/...` name.
    public let ref: String
    public let tipSHA: String

    public init(ref: String, tipSHA: String) {
        self.ref = ref
        self.tipSHA = tipSHA
    }
}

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

    public init(
        sourceDeviceID: String, projectUUID: UUID, history: HydrangeaPinnedHead,
        rootCheckout: HydrangeaPinnedHead, branches: [HydrangeaPinnedBranch],
        headBranch: String, headTipSHA: String
    ) {
        self.sourceDeviceID = sourceDeviceID
        self.projectUUID = projectUUID
        self.history = history
        self.rootCheckout = rootCheckout
        self.branches = branches
        self.headBranch = headBranch
        self.headTipSHA = headTipSHA
    }
}
```

These types belong in NucleicProtocol now because slice 3 must place the pin in protocol DTOs and Core already imports Protocol. Defining them in Core would either create an impossible Protocol→Core dependency or force duplicate wire types. Slice 2 adds only the value types: it must not add a property of any existing DTO, envelope case, capability, or presence record.

A pin builder must validate: both pinned streams are project-scoped (`history` and `worktreeSnapshot`, respectively); both writer IDs equal nonempty `sourceDeviceID`; both project UUIDs equal the outer UUID; normalized key generations agree; the head coordinates equal the opened final manifests; `branches` is nonempty, has unique full refs, and is default-first/current-second; `refs/heads/<headBranch>` is present with `headTipSHA`; the root manifest's `branch` and `branchTipSHA` equal the checked-out branch/tip; and the history validation below proves every promised tip. `createdAtMs` is never copied into a pin or used for ordering; it remains informational at `Sources/NucleicCore/Hydrangea/HydrangeaManifest.swift:81-82` and its twin.

### Dispatch-capture API and typed refusal

Add these declarations beside the existing service-level outcomes at `Sources/NucleicCore/Hydrangea/HydrangeaService.swift:23-57` and `hydrangea/Sources/HydrangeaCore/HydrangeaService.swift:23-57`:

```swift
public enum HydrangeaProjectCaptureError: Error, Sendable, Equatable {
    public enum Ineligibility: Sendable, Equatable {
        /// Missing from the service's latest active registered project inventory. This includes
        /// archived, remote-projection-only, and ephemeral projects.
        case notAdmitted
        case notGitWorktree
        case bareRepository
        case shallowRepository
        case partialClone
        case gitLFS
        case detachedHEAD
        case operationInProgress(String)
        case unmergedIndex
        case captureBlocked(HydrangeaCaptureAdmission)
        case ownerUnavailable
        case projectKeyUnavailable
        /// No project mutation fence is installed, so the waiting reader lease the barrier must
        /// hold cannot be taken; reachable only in harnesses that never construct a node.
        case fenceUnavailable
    }

    case ineligible(Ineligibility)
    /// Three complete attempts (the initial attempt plus two retries) observed different state.
    case captureBusy
}
```

The service API is exactly:

```swift
public func captureProjectForDispatch(
    _ project: HydrangeaService.ProjectInput
) async throws -> HydrangeaMaterializationPin
```

It is inserted near `produceBaseHistoryNow` at `Sources/NucleicCore/Hydrangea/HydrangeaService.swift:544-583` and the identical standalone range. Ordinary I/O, crypto, store, and Git failures propagate unchanged. Expected non-eligibility and instability use the typed error above; do not encode them as strings and do not return a stale/partial pin.

The service retains the latest canonical active project inventory passed to `tick(sessions:projects:now:)` (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:391-435`; standalone same lines). Absence or a mismatching `ProjectInput` is `.notAdmitted`. That is the Core enforcement available in both trees; slice 3's AppStore call site must additionally prove its Project row is active and not `AppStore.ephemeralProjectID` (`Sources/NucleicCore/AppStore.swift:1506,6341-6347`) before invoking this API. Slice 2 does not edit `nodeDispatchChatToMesh`, currently `AppStore.swift:23029-23074`.

### Project mutation fence

Add paired files `Sources/NucleicCore/Hydrangea/HydrangeaProjectMutationFence.swift` and `hydrangea/Sources/HydrangeaCore/HydrangeaProjectMutationFence.swift`. The type lives in Core, not Protocol: it is process-local synchronization and carries no durable or wire state.

```swift
import Foundation

package struct HydrangeaProjectReaderLease: Sendable, Equatable {
    package let id: UUID
    /// Canonically sorted; a nonblocking batch contains only the projects actually granted.
    package let projectUUIDs: [UUID]

    fileprivate init(id: UUID, projectUUIDs: [UUID]) {
        self.id = id
        self.projectUUIDs = projectUUIDs
    }
}

package struct HydrangeaProjectWriterLease: Sendable, Equatable {
    package let id: UUID
    package let projectUUID: UUID
    package let reason: String

    fileprivate init(id: UUID, projectUUID: UUID, reason: String) {
        self.id = id
        self.projectUUID = projectUUID
        self.reason = reason
    }
}

package actor HydrangeaProjectMutationFence {
    package init() {}

    /// Nonblocking periodic-capture admission. The result may contain zero or only a subset of
    /// the requested projects; it never waits behind an active or queued writer.
    package func tryAcquireReaders(
        projectUUIDs: [UUID]
    ) -> HydrangeaProjectReaderLease

    /// Waiting reader used by the dispatch barrier. Cancellation removes a queued request; if
    /// cancellation races a grant, the granted lease is released before cancellation is thrown.
    package func acquireReader(
        projectUUID: UUID
    ) async throws -> HydrangeaProjectReaderLease

    package func releaseReader(_ lease: HydrangeaProjectReaderLease)

    /// FIFO, writer-preferred exclusive project mutation lease.
    package func acquireWriter(
        projectUUID: UUID, reason: String
    ) async throws -> HydrangeaProjectWriterLease

    package func releaseWriter(_ lease: HydrangeaProjectWriterLease)

    /// Deterministic race-test seam: true as soon as writer preference has closed later readers.
    package func hasPendingWriter(projectUUID: UUID) -> Bool
}
```

Deduplicate and sort requested UUIDs by `uuidString`. A periodic reader is granted only where there is no active writer and no queued writer. Any queued writer immediately closes later reader admission for that project. A waiting dispatch reader queues behind all active/queued writers; after the last writer, all readers already waiting at that boundary may be granted together. Writers are FIFO per project. Release is idempotent by lease ID. Empty `reason` is rejected as a programmer error. Continuations must be resumed exactly once on grant or cancellation.

The global lock order is **project first, session second**. Any path needing both calls `HydrangeaProjectMutationFence` before `HydrangeaTransferClaimAuthority`, whose present reader/writer lease model is at `Sources/NucleicCore/Transfer/HydrangeaTransferClaimAuthority.swift:29-59,99-195` and `hydrangea/Sources/HydrangeaTransfer/HydrangeaTransferClaimAuthority.swift:29-59,99-195`. Release in reverse order. No code may acquire a project lease while holding a session lease.

One fence instance is created beside the one transfer authority in `HydrangeaNode.init` (`Sources/NucleicCore/Node/HydrangeaNode.swift:148-215`; standalone `hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift:150-218`) and injected into the durability runtime, replication producer, and transfer engine. Do not create per-service or per-transfer fence instances.

Periodic capture uses `tryAcquireReaders`; dispatch capture uses `acquireReader`; AppStore integration, outbound/inbound session transfer, transfer recovery/import, and later destination materialization use `acquireWriter`. For session transfer, the engine resolves/persists the project UUID before taking the existing session claim, holds both through the same success/failure/committed-but-unconfirmed lifetime, and releases session then project. Its current claim acquisition and retention seams are `Sources/NucleicCore/Transfer/HydrangeaTransferEngine.swift:166-218,221-270,343-415` and the same standalone ranges. An unrecoverable legacy active transfer-to-project mapping closes all periodic capture until that transfer is resolved; unknown is not permission to capture.

`HydrangeaReplicationProducer.runDurabilityProducerPass` must fetch and canonically sort the admitted projects first, call `tryAcquireReaders` for that project set, and filter both projects and their sessions to the UUIDs actually granted **before** it asks `HydrangeaTransferClaimAuthority` for any session readers. It holds that batch project-reader lease across the entire `runtime.tick` call; the service receives only the granted inputs and must not reacquire the same readers. The one-session `captureDurabilitySession`, `rebuildDurabilitySession`, and `retireDurabilitySession` entry paths likewise resolve the project and take a nonblocking project reader before they take a session reader, hold both through the runtime call, then release session before project. A service method entered through these producer paths never acquires a project reader internally. The current producer pass and capture-lease seams are `Sources/NucleicCore/Node/Durability/HydrangeaReplicationProducer.swift:347-400,728-832` and standalone lines 350-403,731-835.

`captureProjectForDispatch` calls the waiting `acquireReader` once and holds that single project lease across history capture, root capture, all stability retries, final-head verification, and pin construction. It releases the reader exactly once on return or throw. The initial pass plus two retries are observations inside one barrier; they are not three separate admissions through which a queued writer could slip.

### Bounded payload and Git stdin APIs

Keep the existing in-memory `HydrangeaPayload.shard(_ payload: Data,...)` and `assemble(...)` for JSONL and lock payloads at `Sources/NucleicCore/Hydrangea/HydrangeaPayload.swift:6-42` and its twin. Add these overloads exactly:

```swift
static func shard(
    fileURL: URL, projectUUID: UUID, crypto: HydrangeaCrypto,
    store: HydrangeaShardStore
) async throws -> [HydrangeaManifest.ShardRef]

static func decryptedChunks(
    _ refs: [HydrangeaManifest.ShardRef], projectUUID: UUID,
    crypto: HydrangeaCrypto, store: HydrangeaShardStore,
    consume: @escaping @Sendable (Data) async throws -> Void
) async throws
```

`shard(fileURL:)` reads at most `maxShardPlaintextBytes` (exactly 2 MiB at `HydrangeaPayload.swift:8`) at a time, seals and stores it immediately, and returns ordered refs. Empty input returns no refs. `decryptedChunks` fetches, verifies, opens, and then awaits `consume` for one ref before fetching the next. That awaited callback is the bounded-backpressure contract: do not replace it with an `AsyncThrowingStream` whose producer can buffer the whole pack.

Add the sink beside `GitCommandResult` and the method beside `runRedirected` in `Sources/NucleicCore/Git/GitRunner.swift:3-24,357-480` and `hydrangea/Sources/HydrangeaCore/Support/GitRunner.swift:3-24,160-283`:

```swift
public struct GitStreamingInputSink: Sendable {
    private let writeImpl: @Sendable (Data) async throws -> Void

    fileprivate init(writeImpl: @escaping @Sendable (Data) async throws -> Void) {
        self.writeImpl = writeImpl
    }

    public func write(_ bytes: Data) async throws {
        try await writeImpl(bytes)
    }
}
```

```swift
@discardableResult
public func runStreamingInput(
    _ args: [String], in cwd: String, env: [String: String] = [:],
    timeout: TimeInterval = GitRunner.defaultTimeout,
    produce: @escaping @Sendable (GitStreamingInputSink) async throws -> Void
) async throws -> GitCommandResult
```

`runStreamingInput` supplies a capacity-one sink backed by a dedicated blocking stdin-writer thread; `write` returns only after the chunk has been fully written or failed. Dedicated blocking reader threads concurrently drain stdout and stderr before exit is awaited. EOF is sent exactly once after `produce` succeeds. Producer error, decryption/checksum failure, cancellation, timeout, or early child exit closes stdin and terminates the captured process tree with the existing SIGTERM/grace/SIGKILL discipline at `Sources/NucleicCore/Git/GitRunner.swift:291-335` (standalone `GitRunner.swift:114-158`). The method awaits the writer and both drains before returning.

Never use `DispatchIO` here. The Linux `DispatchIO` pipe path has previously stranded EOF/backpressure; Foundation pipes plus dedicated reader/writer threads are the frozen portability choice. A serial dispatch queue used only for the existing spawn window is fine; it is not the pipe pump (`Sources/NucleicCore/Git/GitRunner.swift:48-58,264-290`).

### `history-branch-index.json`

The cache lives at `<Hydrangea root>/<projectUUID>/history-branch-index.json`, beside `heads.json` and the retention ledger. The project directory layout and path helpers are at `Sources/NucleicCore/Hydrangea/HydrangeaShardStore.swift:53-73,1689-1706` and the paired standalone file. Its exact JSON shape is:

```json
{
  "v": 1,
  "writers": [
    {
      "writerDeviceID": "device-A",
      "ownerGeneration": 1,
      "keyGeneration": 1,
      "branches": [
        {
          "ref": "refs/heads/main",
          "manifestID": "64-lowercase-hex",
          "tipSHA": "git-object-id",
          "snapshotSeq": 7
        }
      ]
    }
  ]
}
```

It is plaintext, reconstructible, and non-authoritative. Writers sort by UTF-8 bytes of `writerDeviceID`, then generation; branches sort by UTF-8 bytes of full ref. `keyGeneration` is the normalized integer and is never omitted in this local cache. Validate `v == 1`, nonempty unique writer/generation tuples, generation values >= 1, unique valid `refs/heads/...` names per writer, nonempty IDs/tips, and snapshot sequence >= 1. A missing, corrupt, stale, wrong-generation, or head-unreachable cache is discarded and rebuilt by walking the exact local writer lane from `strictWriterHeads`; it never blocks capture and never authorizes an object negative by itself.

`HydrangeaShardStore` owns atomic cache reads/writes so eviction and project-activity serialization stay in one actor. The snapshotter updates the cache only after the final group head advances. A crash before that update merely forces a rebuild; a cache entry not reachable from the current exact writer head is ignored. Do not put this cache in `HydrangeaHead`, a manifest, or a protocol DTO.

## Segmented self-contained project history

The existing project history path currently passes an origin negative from `HydrangeaService.produceBaseHistory` (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:566-582`; standalone same lines), obtains the identity triple in `projectRef(for:)` (`HydrangeaService.swift:260-270` in both trees), and the snapshotter builds one in-memory pack (`Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift:445-487,806-823`; standalone same lines). Slice 2 replaces that behavior for `sessionID == nil`. Session history keeps its present origin-safe thin-pack behavior in `produceSessionHistoryNow` (`HydrangeaService.swift:585-611` in both trees).

For every project-history group, perform these exact steps:

1. Resolve the full ref's tip once with `git rev-parse <full-ref>`. Validate it as an object ID. If the branch cache proves the same ref/tip is already represented by a marked group reachable from the exact lane head and no reseed is owed, return no change.
2. Choose coverage and parent before enumeration. A reseed or new writer epoch is `full` with `parentManifest == nil`. An ordinary changed branch is `selfContainedDelta` parented on the prior lane head. A second promised branch immediately following a full first branch is `selfContainedDelta` parented on the full group's final manifest.
3. Enumerate to a temporary file with exactly `git rev-list --objects --no-object-names <tip>` for `full`. For the second branch use exactly `git rev-list --objects --no-object-names <second-tip> ^<first-tip>`. For a later delta, negatives may include only tips proven reachable from the same exact writer/generation/key-generation lane (the prior group tip and the prior same-ref tip); never use an origin ref or an entry trusted only from the cache.
4. Normalize object IDs with a bounded external merge: fixed-size in-memory runs, bytewise sort/unique within each run, then a streaming k-way merge to one newline-delimited temporary file. Set the comparison explicitly to raw UTF-8/ASCII bytes. Never load the complete list into `[String]` or `Data`, and do not shell out to locale-dependent `sort`.
5. Feed that file to exactly `git cat-file --batch-check=%(objectname) %(objecttype) %(objectsize)`. Parse its redirected output incrementally. Missing/malformed objects fail the group. Greedily form the initial batches in sorted-ID order: append the next object unless its reported size would make the checked running sum exceed `HydrangeaSyncCoordinator.defaultRelayPayloadLimit`; close the current nonempty batch first, and make an individually larger object a singleton. The comparison is `nextSize > limit - runningSize`, never overflowing addition. Batch boundaries never depend on dictionary order, wall clock, existing pack layout, compression guesses, or concurrency.
6. Feed each candidate batch as raw newline-delimited object IDs to exactly `git pack-objects --stdout --threads=1 --no-reuse-delta --no-reuse-object`. Do **not** pass `--thin`, `--revs`, `--delta-base-offset`, revision expressions, or an origin negative. Redirect stdout to a pack file. Every resulting segment is independently indexable and cannot delta against an object outside itself.
7. Shard the pack file with `HydrangeaPayload.shard(fileURL:...)` and measure `sum(ShardRef.byteCount)` with checked `UInt64` addition. If it exceeds `HydrangeaSyncCoordinator.defaultRelayPayloadLimit` (4 × 1024 × 1024 bytes at `Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift:122-125`; standalone same lines) and the batch contains more than one ID, discard the candidate pack and recursively bisect the sorted ID interval at its exact midpoint. Process left before right. Repacking, not byte-slicing, defines the segments. Candidate shards already written are unheaded immutable orphans and remain subject only to the existing grace collector.
8. A one-object pack above 4 MiB is legal. Keep it as one segment and surface its total as direct-link-required in diagnostics; cutting its ciphertext into 2 MiB shards does not make the manifest relay-safe. The same limitation presently applies to one oversized root-checkout pack.
9. An empty object set produces one valid zero-shard metadata segment (`count == 1`, `index == 0`) so a moved/ref-only branch is still represented. Otherwise, retain the final pack files on disk until deterministic bisection is complete and `count` is known. Reject more than `UInt32.max` segments.
10. Mint one canonical uppercase UUID `captureID`. Store manifests in sorted segment order. All share `captureID`, zero-based `index`, final `count`, coverage, full branch ref, final `branchTipSHA`, writer, owner generation, normalized key generation, and project. Segment 0 names the chosen prior-group parent; segment N names segment N-1. Every segment consumes the next checked `snapshotSeq`. A parentless reseed continues above the old head's sequence in the same epoch; a new epoch begins at sequence 1.
11. Store all segment shards and all encrypted manifests, but call `advanceHead` exactly once, for the final segment. Never expose an intermediate segment as a lane head. A crash before that call leaves the prior head unchanged; the partial immutable blobs are unobservable through head gossip and age out only under the normal orphan grace.
12. After the final head advance, atomically update `history-branch-index.json`. Then and only then may the service announce the head. The first promised branch is the Project default. Resolve the root checkout with `git symbolic-ref --quiet --short HEAD`; when distinct, append its full `refs/heads/...` ref second. Keep both in the single project `history` stream—branch remains manifest content, not a stream-key dimension.

`snapshotHistory` remains source-compatible for session callers at `Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift:432-487` and the paired file. Add a project-only helper consumed by the service; it must reject `sessionID != nil` rather than silently applying segmented semantics to a session. The existing bounded 32-hop same-ref lookup at `HydrangeaSnapshotter.swift:839-856` is replaced for the project lane by the validated branch cache/rebuild; session callers may retain the existing walk.

Every temporary-list, temporary-pack, shard-store, and atomic-cache write must propagate disk-full and other filesystem errors, close handles, and remove only its own named temporary files. Do not use the 2 GiB Hydrangea policy cap as a claim that physical space exists. A failed producer leaves the old lane head; destination physical-space preflight/rollback belongs to the later materializer, but slice 2's streaming restore must likewise leave pending heads uncommitted on `ENOSPC`.

### Receiver validation

Before applying the first pack, walk from the exact pinned history manifest to its parentless start and validate every manifest against the pinned stored key. The target and every parent must have the same project UUID, `history`, nil session, writer ID, owner generation, and normalized key generation. Position must strictly decrease walking backward.

In oldest-to-newest order, partition only on `captureID` changes and require for each group:

- every manifest has nonnil `historySegment` and `.gitPack` payload;
- one canonical capture ID, coverage, full branch ref, final tip, and count;
- exactly `count` manifests, indices exactly `0...(count - 1)`, no gaps/duplicates/reordering;
- adjacent `snapshotSeq` values and exact parent linkage between segments;
- the first reachable group is `full` and its index-0 manifest is parentless; and
- every later reachable group is `selfContainedDelta`. A later parentless `full` is a restart and, by definition, is the first group in the closure walked from the selected head.

Any legacy nil marker, `full` group that depends on a parent, `selfContainedDelta` at the chain root, missing/reordered segment, cross-lane parent, or inconsistent group field is `HydrangeaRestoreError.incompleteHistoryBase` or `.invalidHistorySegments(...)`, never a best-effort apply. Add these exact cases to the existing error enum at `Sources/NucleicCore/Hydrangea/HydrangeaPayload.swift:45-53` and its twin:

```swift
    case incompleteHistoryBase
    case invalidHistorySegments(String)
    case promisedTipMissing(String)
    case connectivityCheckFailed(String)
```

Apply groups oldest-to-newest and segments by index. After every pack succeeds, run `git cat-file -e <tip>^{commit}` separately for each unique pinned branch tip. Then run one scoped connectivity traversal:

```text
git rev-list --objects --no-object-names --missing=print <tip-1> <tip-2> ...
```

Nonzero exit, malformed output, or any output line beginning `?` fails the restore. This check is intentionally rooted only at the promised tips; it must not let unrelated refs in an existing repository decide whether the received closure is complete.

## Root-checkout stream and exact capture barrier

The root stream key is exactly:

```swift
HydrangeaStreamKey(
    projectUUID: project.uuid, stream: .worktreeSnapshot, sessionID: nil)
```

Session snapshots remain nonnil-session. The existing two-tree implementation is `HydrangeaSnapshotter.snapshotWorktreeWithActivity` at `Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift:149-423` and its standalone twin. Refactor its tree-building portion into one shared internal routine with two scratch-index policies: the existing persistent per-session index, and two fresh independent per-root validation indexes. Session capture invokes it with the session worktree path; root capture invokes it with `project.rootPath` exactly, never a session path inferred from the same project. Preserve session behavior, including its deliberate unmerged-index single-tree fallback; root capture must reject unmerged state instead (`HydrangeaSnapshotter.swift:249-260`; `HydrangeaSnapshotRestoreTests.swift:532-569` in both trees).

For a root capture:

1. Require the project in the latest admitted inventory, capture admission `.admitted`, an owner ID, project key, enrolled non-shallow/non-partial/non-LFS repository, `git rev-parse --is-inside-work-tree == true`, and `git rev-parse --is-bare-repository == false`. The current enrollment probe is `Sources/NucleicCore/Hydrangea/HydrangeaService.swift:235-257` and its twin.
2. Under a waiting project reader lease, resolve `git symbolic-ref --quiet --short HEAD` and `git rev-parse HEAD`. A failed symbolic ref is `.detachedHEAD`; never fabricate a branch.
3. Resolve the per-worktree Git directory. Extend the operation-state helper to include bisect (`BISECT_LOG`/`BISECT_START`) and reject merge, rebase, cherry-pick, revert, or bisect. The linked-worktree-aware implementation is `GitWorktreeManager.operationInProgress` at `Sources/NucleicCore/Git/WorktreeManager.swift:568-600`. Extract its path resolution into a shared Foundation-only probe available to the standalone snapshotter, and make `GitWorktreeManager.operationInProgress` delegate to it; do not duplicate a `.git is directory` assumption.
4. Reject any output from `git ls-files -u`. Root exactness never collapses stage 1/2/3 entries.
5. Record the raw output of `git status --porcelain=v2 --no-renames --untracked-files=all`; run real-index `git write-tree`; resolve the actual index with `git rev-parse --path-format=absolute --git-path index`; and hash its bytes after `write-tree` has completed.
6. Create fresh scratch index A inside that per-worktree Git directory, seed it with `git read-tree <captured-tip>`, run `git add -A`, then `git write-tree`. Ignored files remain excluded and untracked-unignored files are included, matching the current scratch flow at `HydrangeaSnapshotter.swift:262-285`.
7. Build the root wt/idx anchor commits and thin root pack with the existing worktree algorithm. Root history is already produced first, so the `^<branch-tip>` thin-pack dependency is valid. Root-pack segmentation is not added in slice 2; an oversized root manifest is direct-only.
8. Before storing/advancing, independently repeat every stability observation: symbolic branch, HEAD, operation markers, `ls-files -u`, porcelain bytes, real-index tree and index-file digest. Create fresh scratch index B from the original tip and repeat `read-tree`, `add -A`, `write-tree`. Require both worktree tree IDs, both real-index tree IDs/digests, both porcelain byte sequences, branch, and tip to match. Scratch B must not reuse A's file or stat cache. Always remove A/B and their `.lock` files.
9. A mismatch returns an internal unstable outcome. While retaining the same waiting reader lease, `captureProjectForDispatch` retries the **entire** sequence—history decisions included—twice. After three failed attempts it throws `.captureBusy`; no new root head or pin is published. External editor writes cannot take this fence, so double validation is mandatory even under a reader.
10. On stability, persist the root manifest/head under the exact local writer epoch. The pin is returned only after both history and root final heads have durably advanced and still open as the exact local writer/key-generation lane.

The shared anchor writer currently takes a session string and dual-maintains refs at `Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift:612-629,689-741` and its twin. Root capture uses these exact local-only refs, with the canonical uppercase project UUID:

```text
refs/nucleic/carbon/root-checkout/<projectUUID>/wt
refs/nucleic/carbon/root-checkout/<projectUUID>/idx
refs/nucleic/hydrangea/root-checkout/<projectUUID>/wt
refs/nucleic/hydrangea/root-checkout/<projectUUID>/idx
```

Do not pass `"root-checkout"` through the session-ID safety helper and do not omit the project UUID. Refs live in the common object database; UUID scoping prevents two separately registered linked roots of one repository from overwriting one another. Scratch indexes and operation markers live in each root's per-worktree Git directory (`HydrangeaSnapshotter.swift:594-605,802-804`). `.git` may be a pointer file.

### Cadence, checkpointing, retention, and viewer

Maintain independent `projectCadences: [UUID: HydrangeaCadence]` and `projectLastTicked: [UUID: Date]` beside session cadence state (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:154-160`; standalone same lines). `HydrangeaCadence` already implements 20→40→80→120 second no-op backoff and activity reset at `Sources/NucleicCore/Hydrangea/HydrangeaCadence.swift:3-51` and its twin; reuse it unchanged.

`tick(sessions:projects:now:)` iterates every canonical admitted project, not `touchedProjects`, after session work (`HydrangeaService.swift:391-435` in both trees). The producer has already restricted this call's inputs to the UUIDs in its nonblocking batch reader lease; a refused project is absent and its cadence is not mutated. `tick` must not reacquire and thereby deadlock/starve a queued writer. A changed history or root snapshot records a snapshot; a clean/identical project records a no-op. A future watcher calls a project-level `noteProjectActivity(projectUUID:)`; dispatch capture is immediate and resets the project cadence without waiting for its deadline.

Checkpoint the nil-session root lane every 32 successful **snapshot groups**, not every history segment and not every timer tick. Today one root capture is one group. Preserve `HydrangeaSnapshotter.checkpointSegmentDepth == 32` (`Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift:94-99`). Use the slice-1 writer-discriminated retention transaction so a severed predecessor is pinned before the new head is visible; K remains 8 through `HydrangeaRestore.defaultRestorePointLimit` at `Sources/NucleicCore/Hydrangea/HydrangeaRestore.swift:173-179` and the paired file. Project history is never K-trimmed.

The Store Viewer currently deliberately filters to nonnil session snapshots in `Sources/NucleicApp/Panels/HydrangeaStoreViewerWindow.swift:396-418`. Add a separate `Root checkouts` disclosure before `Session snapshots`: group nil-session worktree heads by `ownerDeviceID` (unknown lane last), sort writers bytewise, and identify rows by `HydrangeaStoredHeadKey(head:)`, not the bare stream key. Show writer, owner generation, snapshot sequence, normalized key generation, and manifest-ID prefix. It is disclosure only—no materialize/rebuild button in slice 2. This file has no standalone UI twin.

Re-verify the slice-1 generic-restore exclusion after merge at `HydrangeaSyncCoordinator.ensureProjectCurrentWithActivity` (`Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift:1177-1203`; standalone same lines). Root heads may be backfilled explicitly, but may never become the generic newest-session restore locator.

## Marked full reseed and readiness

On the first project-history production by a new build, inspect the exact local writer lane. A lane is materialization-ready only if walking from its current head reaches a valid, contiguous marked `full` group and every successor is a valid `selfContainedDelta` group under the same owner/key generation. An absent marker—including an old local-only chain that probably contains the graph—is not proof and yields `incompleteHistoryBase`.

For every enrolled admitted project writer lane that lacks that proof:

1. Resolve/resume its slice-1 writer epoch with `ensureWriterEpoch`; never inspect a foreign writer when choosing the epoch.
2. Produce the default branch as a parentless marked `full` group with no origin negative.
3. If root HEAD is a distinct attached branch, produce it second as a `selfContainedDelta` group parented on the full group's final manifest and enumerated as `<head-tip> ^<default-tip>`.
4. Produce a parentless nil-session root snapshot for a new epoch; the new stream's first capture is naturally parentless. If slice 1 incremented an existing local writer epoch after proven lane loss, both history and root must be parentless before either is announced.
5. Set internal readiness only after the final marked history head and root head both open, match the local writer/epoch/key generation, and all referenced shards exist. `captureProjectForDispatch` performs the same check before returning.

The later `HydrangeaChatDispatch.hasDurableHeads` field is not added in this slice. When slice 3 adds it, it may be true only from this readiness proof. A successful old unmarked pack apply, an origin clone that happens to fill missing objects, a foreign writer's full lane, or a cache entry never qualifies.

This slice removes the origin negative for **all enrolled project-scoped history production**, not merely dispatch-time local-only projects. The current local-only whole-graph coverage test is `Tests/NucleicHydrangeaTests/HydrangeaServiceTests.swift:146-158` and `hydrangea/Tests/HydrangeaCoreTests/HydrangeaServiceTests.swift:146-158`; extend it rather than preserving cloned-project partial bases.

### Amendment — the project-content policy gate

The paragraph immediately above is **superseded**: as shipped, slice 2 removes the origin negative for **local-only projects only**, and the whole-graph extension it describes is what the `.allEnrolledProjects` setting below turns on. Every enrolled project reaching the new path unconditionally is a behavior change far wider than the slice's stated scope — an ordinary cloned repository of any size would reseed a parentless `full` group carrying its entire graph, with no origin negative, at first tick after upgrade, before any of the sizing, pacing, or eviction work the later slices add. The switch exists so the new path can be exercised end to end (and turned on wholesale in a test) while the default keeps cloned projects on exactly their pre-slice-2 behavior until slice 5 decides the rollout.

```swift
public enum ProjectContentPolicy: Sendable, Equatable {
    case localOnlyProjects    // default
    case allEnrolledProjects
}

// on HydrangeaService
public var projectContentPolicy: ProjectContentPolicy = .localOnlyProjects
public private(set) var projectContentDiagnostics: [UUID: String] = [:]
```

A project takes the new path when `policy == .allEnrolledProjects`, or when the admitted `ProjectRef.localOnly == true`. An excluded project keeps **exactly** pre-slice-2 behavior, with no partial adoption:

- one legacy thin-pack capture per production via `snapshotHistory(ref:baseSHA:originSafeSHA:)`, with `lastKnownOriginDefault` supplied as the negative — no segmentation, no coverage marker, no `historySegment`;
- no root-checkout capture and no nil-session `worktreeSnapshot` head;
- never a reseed, and never materialization-ready — so it is never a dispatch pin source;
- `captureProjectForDispatch` throws `.ineligible(.projectContentPolicyExcluded)`, after the shape probes so an ineligible *repository* still reports the more specific reason;
- the periodic pass records a human-readable reason in `projectContentDiagnostics` rather than failing the tick.

`Ineligibility` gains two cases in this slice: `projectContentPolicyExcluded` and `defaultBranchMissing(String)`.

### Amendment — the reseed pass

`promisedBranchRefs` probes the configured default branch with `git rev-parse --verify --quiet refs/heads/<default>` before promising it. Strict callers (dispatch capture) throw `.ineligible(.defaultBranchMissing(name))`; the periodic pass skips the ref, records the diagnostic, and still captures whatever the attached HEAD branch resolves to. A promised ref that does not resolve would otherwise be captured as a pin the receiver can never satisfy.

A reseed is rate-limited to **one project per producer pass**. The pass is identified by the project's own last-ticked stamp, so the decision is derived from lane state and a restart mid-rotation resumes rather than restarting: the grant goes to the first owed project after `lastReseededProjectUUID` in `uuidString` order, wrapping when a whole pass was held back by the cursor alone. A reseed is the most expensive capture the producer can make, and before this every owed project took one on the same tick.

A pass that reseeds a lane sets `laneRestarted` for **every** ref it promises in that pass, not only the reseeded one. The `.unchanged` fast path compares the promised ref against the branch-index entry for the lane, and after a restart a quiescent second branch matches an entry describing the chain that was just severed — so it would be skipped, and the pin would name a ref no group in the new chain carries. Suppressing the fast path for the whole pass makes the first pass after a reseed complete: every promised ref appears in `proven`. The `validatedProjectPin` failure that follows is recorded as a diagnostic rather than swallowed.

`produceBaseHistoryNow` (the §17.4 release fence) computes the **same** reseed decision as the periodic path, subject to the same policy gate. A fence release that produced an unmarked group would leave the lane owing a reseed the fence had just spent its capture opportunity not taking.

### Amendment — the branch cache across a reseed

`history-branch-index.json` stays non-authoritative, and two rules keep it that way across a chain restart:

1. Writing a `full` group **restarts the writer's lane from empty** before adding the new ref, because a parentless full group reaches none of the entries that described the old chain.
2. A cache entry is valid only when the current lane head **reaches it along parent links**, proven by the same bounded walk the rebuild performs. Sequence order survives only as the cheap pre-filter it always was: a parentless `full` group restarts the chain *above* the old sequences while reaching none of them, so "at or below the head's sequence" stopped implying "behind the head". Rule 2 is what protects a store carried over from a build without rule 1, whose severed entries are already on disk and pass every field check.

The single newest-first lane walk does both jobs at once — it strikes cached manifests off as it reaches them and accumulates the rebuild that is needed anyway — so a valid cache still stops the walk early and an invalid one has already paid for its replacement.

### Amendment — the root change probe

A root capture runs the two `.freshValidation` observations of step 8 only when something may have changed. Before them, a third scratch-index policy `.persistentRootProbe` takes one **fully stat-cached** observation against a persistent per-root scratch index — branch, `rev-parse HEAD`, `write-tree` against that index, the porcelain digest, and the real index file's digest — and compares it with the probe remembered for that project this launch. An identical probe on a non-exact capture returns `.unchanged` without building a validation tree; a changed probe, an `exact: true` capture, and every capture that publishes still perform the full double validation of step 8 unchanged. Without this, a quiet project re-hashed its entire worktree twice on every 20-second tick.

## Streaming restore and deferred head publication

`HydrangeaRestore.apply` currently assembles all shards, writes another complete pack file, and calls redirected `index-pack` (`Sources/NucleicCore/Hydrangea/HydrangeaRestore.swift:389-407`; standalone same lines). Replace only the Git-pack payload path with:

```swift
let result = try await git.runStreamingInput(
    ["index-pack", "--fix-thin", "--stdin"], in: repoPath
) { sink in
    try await HydrangeaPayload.decryptedChunks(
        manifest.shards, projectUUID: manifest.project.uuid,
        crypto: crypto, store: store
    ) { chunk in
        try await sink.write(chunk)
    }
}
```

A zero-shard metadata segment performs no `index-pack` call. Every nonempty segment uses the call above and treats nonzero exit as `packApplyFailed`. The implementation never calls `assemble` or creates a pack-sized `Data`/temporary input file. Keep `assemble` for native JSONL restore at `HydrangeaRestore.swift:338-360` and lock payloads.

Add a project-history entry point for the validation algorithm above:

```swift
public func applyProjectHistory(
    _ pin: HydrangeaMaterializationPin, repoPath: String
) async throws
```

Add a root replay primitive, without project creation/ref installation:

```swift
public func redirtyExistingWorktree(
    projectUUID: UUID, manifestID: String, at worktreePath: String
) async throws
```

`redirtyExistingWorktree` requires a nil-session root manifest, applies its history-dependent pack closure, requires current `HEAD` to equal `branchTipSHA`, then performs the existing two replay steps exactly: `git read-tree -u -m <tip> <worktreeTreeSHA>`, `git read-tree <indexTreeSHA>`, and best-effort `git update-index --refresh` (`Sources/NucleicCore/Hydrangea/HydrangeaRestore.swift:157-170`; standalone same lines). It does not create a repository, branch, or worktree; those remain slice 3.

Fetching and applying a restore must not advance a local head on pack/decryption/connectivity/root-replay failure. Today `HydrangeaSyncCoordinator.executeBackfill` advances selected heads at `Sources/NucleicCore/Hydrangea/HydrangeaSyncCoordinator.swift:1249-1365` before `HydrangeaService.restoreWorktree` invokes the restore at `Sources/NucleicCore/Hydrangea/HydrangeaService.swift:1308-1345` (paired ranges are identical). Refactor the restore-specific route into a staged internal result containing the locator and pending exact-lane heads. `fetchCopies` retains immediate head adoption; `restoreWorktree` and future materialization fetch/store/verify blobs, apply and validate Git, then commit pending heads. A failure or cancellation discards the in-memory pending list and advances none. A crash after indexing but before head advance leaves harmless Git objects and retries idempotently.

Do not solve this by rolling a head backward, deleting shared Git objects, or weakening coordinator honest-holder validation. The store's per-lane monotonic rule remains unchanged.

## Worker 1 — metadata, pin vocabulary, segmented producer, and branch cache

### Owned regions

In both trees, own only:

- `HydrangeaMessages.swift`: the new pin declarations inserted after `HydrangeaHead` (`Sources/NucleicProtocol/Sync/HydrangeaMessages.swift:59-132`; `hydrangea/Sources/HydrangeaProtocol/Sync/HydrangeaMessages.swift:59-132`). Do not add fields to existing DTOs.
- `HydrangeaManifest.swift`: `HydrangeaHistoryCoverage`, `HydrangeaHistorySegment`, `HydrangeaManifest.historySegment`, its initializer assignment, and segmented manifest tests (`Sources/NucleicCore/Hydrangea/HydrangeaManifest.swift:13-148`; standalone same lines).
- `HydrangeaPayload.swift`: only the new `shard(fileURL:...)` overload, beside current `shard(_:)` at lines 6-27 in both trees. Worker 2 owns `decryptedChunks` and restore errors.
- `HydrangeaSnapshotter.swift`: only `snapshotHistory`, `snapshotHistoryWithActivity`, new helpers named `snapshotProjectHistoryGroup`, `enumerateProjectHistoryObjects`, `packProjectHistorySegments`, and `latestProjectHistoryByBranch`, the file-pack support those functions call, and final-group-only `putManifest`/head publication. Current seams are lines 425-487, 806-856, and 960-988 in both trees. Do not edit `snapshotWorktreeWithActivity`, scratch-index, or anchor functions.
- `HydrangeaShardStore.swift`: only new `historyBranchIndex(projectUUID:)`, `replaceHistoryBranchIndex(_:projectUUID:)`, their private codec/path support, and the cache value types. Do not touch slice-1 head, epoch, retention, migration, GC, or eviction regions.
- Tests: only new named pin/segment/segmentation/cache cases in paired `HydrangeaManifestTests.swift`, `HydrangeaWireTests.swift`, and `HydrangeaSnapshotRestoreTests.swift`. Do not edit existing cases except the canonical helper needed to pass `historySegment: nil` explicitly if compilation requires it.

### Required tests

Add paired tests that prove legacy manifest hashes are unchanged; full and delta manifests have deterministic new hashes; pin JSON round-trips with absent key generation; a generated compressible history becomes independently indexable segments at or below 4 MiB ciphertext; an incompressible multi-object history bisects deterministically; one incompressible object above the limit is retained and reported direct-only; an empty delta gets one zero-shard segment; a simulated throw after any nonfinal segment leaves the old lane head byte-identical; producer peak resident/buffered bytes remain bounded to one object-list run, one pack segment, and one 2 MiB plaintext chunk rather than total pack size; missing/corrupt branch cache rebuilds from the exact lane; and two writers' cache entries never cross-authorize negatives.

### Dependency and commands

Worker 1 lands first. It freezes every declaration consumed by Workers 2 and 4. Run from the repository root in a scratch Linux container:

```sh
swift build --package-path hydrangea
swift test --package-path hydrangea --filter 'HydrangeaManifestTests|HydrangeaSnapshotRestoreTests'
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
```

Then run the monorepo leg on the isolated macOS builder, because the root package includes Apple-only targets:

```sh
swift build --target NucleicProtocol
swift build --target NucleicCore
swift test --filter 'HydrangeaManifestTests|HydrangeaWireTests|HydrangeaSnapshotRestoreTests'
```

## Worker 2 — streaming Git restore and segment validation

### Owned regions

After Worker 1 lands, own only:

- paired `GitRunner.swift`: `GitStreamingInputSink`, `runStreamingInput`, and private helpers named `pumpStreamingInput`, `drainStreamingOutput`, and `finishStreamingProcess` beside `runRedirected` (`Sources/NucleicCore/Git/GitRunner.swift:357-480`; standalone `hydrangea/Sources/HydrangeaCore/Support/GitRunner.swift:160-283`). Reuse, but do not rewrite, process-tree termination at monorepo lines 291-355 / standalone lines 114-178.
- paired `HydrangeaPayload.swift`: only `decryptedChunks` and the four additive `HydrangeaRestoreError` cases (current lines 29-53 in both trees). Do not edit either shard overload.
- paired `HydrangeaRestore.swift`: `chain`, `apply`, new `applyProjectHistory`, new `redirtyExistingWorktree`, and new helpers named `validateHistorySegments` and `verifyPromisedTips` (current lines 372-407 plus replay lines 157-170 in both trees). Keep JSONL `assemble` at lines 338-360.
- paired `HydrangeaSyncCoordinator.swift`: only the restore-specific staged-head result and the head-commit portion of `prepareRestoreWithActivity`/`executeBackfill` (current lines 1140-1174 and 1249-1365). Do not touch slice-1 writer selection, peer maps, preflight, or generic nil-session filtering.
- paired `HydrangeaService.swift`: only `restoreWorktree`'s staged apply-then-head-commit order (current lines 1308-1345).
- Tests: only new named streaming/segment-validation/deferred-head cases in paired `HydrangeaSnapshotRestoreTests.swift` and `HydrangeaSyncCoordinatorTests.swift`.

### Required tests

Add paired tests that apply a pack much larger than the pipe window while stderr is nonempty; cancel while stdin is backpressured and prove child/descendants and all pump threads exit; inject shard checksum/decryption failure midstream; reject missing, duplicated, and reordered segments; reject inconsistent count/capture/branch/tip/coverage; reject an unmarked origin-dependent base even when the destination already has the omitted origin objects; apply a full default group plus self-contained current-branch delta into an empty `git init` repository and prove both tips pass `cat-file` and connectivity; prove restore memory is bounded independently of pack size; prove no local head advances on stream/index/connectivity/root-replay failure; and prove a successful apply commits every pending exact-lane head only after Git validation.

### Commands

Run in a scratch Linux container:

```sh
swift build --package-path hydrangea
swift test --package-path hydrangea --filter 'HydrangeaSnapshotRestoreTests|HydrangeaSyncCoordinatorTests'
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
```

Then run the monorepo leg on the isolated macOS builder:

```sh
swift build --target NucleicCore
swift test --filter 'HydrangeaSnapshotRestoreTests|HydrangeaSyncCoordinatorTests'
```

## Worker 3 — project mutation fence and lock-order integration

### Owned regions

Worker 3 may run in parallel with Worker 2 after Worker 1's type freeze. Own only:

- the two new `HydrangeaProjectMutationFence.swift` files and their convergence mapping/count/README entries;
- paired `HydrangeaNode.swift`: the single fence construction/property and dependency injection beside transfer authority creation (`Sources/NucleicCore/Node/HydrangeaNode.swift:47-61,148-217`; standalone lines 49-63,150-220);
- paired `HydrangeaDurabilityRuntime.swift`: only factory construction parameters needed to inject the same fence (`Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift:200-223,239-266`; standalone lines 202-225,241-268);
- paired `HydrangeaReplicationProducer.swift`: `runDurabilityProducerPass`, `captureDurabilitySession`, `rebuildDurabilitySession`, and `retireDurabilitySession` lease ordering (`Sources/NucleicCore/Node/Durability/HydrangeaReplicationProducer.swift:347-400,728-832`; standalone lines 350-403,731-835);
- paired `HydrangeaTransferEngine.swift`: dependency state, `transfer`, `receiveOffer`, active-claim recovery, and reverse-order release (`Sources/NucleicCore/Transfer/HydrangeaTransferEngine.swift:97-151,166-270,343-415`; standalone same ranges);
- paired transfer-engine dependency state may add an injected authoritative session/project resolver. `TransferRequest`, `TransferOffer`, `TransferCompletion`, and transfer bundle DTOs are unchanged: outbound resolves the project from the local session before either lock, and inbound resolves it from the offer's existing project identity before either lock. Only the local `SessionTransferLock` persistence row (`Sources/NucleicCore/Transfer/SessionTransferLock.swift:46-73`; standalone same lines) may gain `public let projectUUID: UUID?`, append `projectUUID` to `CodingKeys`, append `projectUUID: UUID? = nil` as the initializer's final parameter, and assign it. Synthesized Codable omits/decodes the optional when absent, so recovery can reacquire the project writer before the session writer without a wire change. An unresolved new transfer fails before claim acquisition; an unresolved legacy active row triggers the fail-closed periodic-capture rule above.
- monorepo-only `AppStore.swift`: wrap exactly the `controller.integrate` calls in `performShip` (`Sources/NucleicCore/AppStore.swift:7385-7465`), `integrateOpenSession` (`AppStore.swift:14337-14349`), and the remote `integrate` (`AppStore.swift:21945-21962`). Resolve the session's project UUID before lease acquisition, acquire the project writer before invoking the full controller call, and release after its success/error and after the fenced release-head calculation. Do not edit dispatch code.
- Tests: only new project-fence cases beside `Tests/NucleicCoreTests/HydrangeaTransferClaimRaceTests.swift:8-126` and `hydrangea/Tests/HydrangeaTransferTests/HydrangeaTransferClaimRaceTests.swift:8-126`, plus transfer-engine cases whose names begin `projectFence`.

The project writer wraps the entire `WorktreeManager.integrate` operation, not an inner merge command. That method spans stash, checkout, merge/rebase/squash, dirt restore, and branch resync at `Sources/NucleicCore/Git/WorktreeManager.swift:750-881`.

### Required tests

Prove a project reader blocks integration, outbound transfer, inbound import, and the reserved destination-materialization writer seam; an active writer blocks periodic readers; a waiting writer immediately prevents later periodic readers; an earlier reader drains before the writer; a waiting dispatch reader runs after the writer; two projects proceed independently; batch reader grants are sorted and omit only blocked projects; acquisition order is project then session in every producer/transfer path; release is session then project; cancelling queued reader/writer requests leaks no continuation or lease; committed-but-unconfirmed transfer retains both writers across retry/recovery; and an unresolved active legacy transfer disables periodic capture rather than failing open.

### Commands

Run the portable leg in a scratch Linux container:

```sh
swift build --package-path hydrangea
swift test --package-path hydrangea --filter 'HydrangeaTransferClaimRaceTests|SessionTransferTests'
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
```

The monorepo `NucleicCoreTests` target is Darwin-only (`Package.swift:200-213`), so after the container leg run on the isolated macOS builder:

```sh
swift build --target NucleicCore
swift test --filter 'HydrangeaTransferClaimRaceTests|SessionTransferTests'
```

## Worker 4 — root capture, cadence, reseed, capture API, and disclosure

### Owned regions

Worker 4 starts after Workers 1, 2, and 3 land. Workers 2 and 3 may run in parallel after Worker 1; Worker 4 is the integration leaf because its exact-root replay tests consume Worker 2's restore primitive and its capture paths consume Worker 3's fence. Own only:

- paired `HydrangeaSnapshotter.swift`: `snapshotWorktree`/`snapshotWorktreeWithActivity`, new helpers named `buildTwoTreeSnapshot`, `captureStableRootCheckout`, and `updateRootCheckoutAnchors`, scratch-index resolution, anchor naming/update/delete, and snapshot-group depth (`Sources/NucleicCore/Hydrangea/HydrangeaSnapshotter.swift:123-423,594-741,802-804,859-879`; standalone same lines). Do not edit Worker 1's history/object-segmentation helpers.
- monorepo `GitWorktreeManager.operationInProgress` only (`Sources/NucleicCore/Git/WorktreeManager.swift:568-600`) and a new paired Foundation-only helper named `HydrangeaGitWorktreeStateProbe` in `Sources/NucleicCore/Git/HydrangeaGitWorktreeStateProbe.swift` / `hydrangea/Sources/HydrangeaCore/Support/HydrangeaGitWorktreeStateProbe.swift`. Do not edit `integrate`; Worker 3 owns its callers.
- convergence mapping/count/README entries only for the `HydrangeaGitWorktreeStateProbe.swift` pair. Worker 3 owns the corresponding entries for `HydrangeaProjectMutationFence.swift`; do not reorder either table.
- paired `HydrangeaService.swift`: project cadence state, `tick`, `tickSession` only where duplicate project production is removed, `produceProjectBaseHistory`, `produceBaseHistory`, new reseed/readiness helpers, and `captureProjectForDispatch` (`Sources/NucleicCore/Hydrangea/HydrangeaService.swift:130-167,378-456,544-611,801-840`; standalone same ranges). Do not edit restore, eviction, serving, or wire integration.
- `Sources/NucleicApp/Panels/HydrangeaStoreViewerWindow.swift`: only `rebuildDisclosure` and new root disclosure helpers at lines 396-440.
- Tests: new named cadence/reseed/dispatch-root cases in paired `HydrangeaServiceTests.swift`, new named root-capture/root-replay cases in paired `HydrangeaSnapshotRestoreTests.swift`, the already-owned slice-1 generic-root exclusion test in paired `HydrangeaSyncCoordinatorTests.swift` only for verification (no production coordinator edit), and viewer snapshot tests if an existing monorepo UI seam exists.

### Required tests

Add paired coverage for: every admitted enrolled project ticks without any session; cloned project production has no origin negative; default then distinct current branch ordering; branch switches append without changing namespace; first new-build production emits a parentless marked full baseline; unmarked old local-only and origin-dependent chains never become ready; a full baseline plus root head returns an exact same-writer pin; instability retries the whole barrier exactly twice then throws `.captureBusy`; detached HEAD, bare/non-worktree, shallow, partial/promisor, LFS, merge, rebase, cherry-pick, revert, bisect, and unmerged index return the matching typed ineligibility; a content change between passes with identical porcelain text is caught by the independent tree build; staged/unstaged/untracked/deleted state from a nil-session root snapshot is byte- and stage-identical after `redirtyExistingWorktree`; a linked-worktree `rootPath` resolves its own Git dir; two linked roots of one common repository retain distinct project-UUID anchors; root checkpoints occur every 32 changed groups, retain K = 8 per writer lane, and classify as `projectRootSnapshot`; nil-session root remains excluded from generic session restore; and the Store Viewer groups root rows by writer without collapsing duplicate bare keys.

### Commands

Run portable production and tests in a scratch Linux container:

```sh
swift build --package-path hydrangea
swift test --package-path hydrangea --filter 'HydrangeaServiceTests|HydrangeaSnapshotRestoreTests|HydrangeaSyncCoordinatorTests'
python3 tools/hydrangea-convergence/check.py
python3 tools/hydrangea-purity/check.py
```

The root package and Store Viewer require the isolated macOS builder. Run:

```sh
swift build --target NucleicCore
swift build --target NucleicApp
swift test --filter 'HydrangeaServiceTests|HydrangeaSnapshotRestoreTests|HydrangeaSyncCoordinatorTests'
```

## Explicitly not in slice 2

Do not implement any of the following, even if a nearby type makes it tempting:

- no fields on `HydrangeaChatDispatch`, `WireCreateProjectRequest`, `WireProjectCreated`, `HydrangeaHeadsReply`, `StartChatRequest`, `ProjectDescriptor`, `RunnerPresence`, `TransferRequest`, `TransferOffer`, `TransferCompletion`, any transfer bundle, or another wire DTO; the optional project UUID allowed above is local `SessionTransferLock` persistence only;
- no `WireCapabilities.canMaterializeProjects`, no scorer `materialize` arm, no applied-pin proof, and no materialization presence/key-generation inventory;
- no call from `AppStore.nodeDispatchChatToMesh` or parked-dispatch drain to `captureProjectForDispatch`; slice 2 only freezes and tests the service API (`Sources/NucleicCore/AppStore.swift:23029-23074`);
- no destination `materializeProject`, project creation, branch/ref installation, GRDB namespace binding, prepared start, dispatch journal, or acquisition/start timeout work;
- no key distribution, key rotation, runner-vault work, or `"hydrangea-project-key-bundle"`;
- no `HydrangeaHoldingReason.materialized`, tenancy/cap exemption, acquisition values `"held"`/`"materialized"`/`"cloned"`, or UI progress phases;
- no claim that an oversized single history object or root pack is relay-safe; and
- no changes to session-transfer bundle semantics beyond the process-local project fence and the minimum optional persistence needed to recover its lock order.

## Twin, review, and completion rule

Every Core, Protocol, Node, Transfer, and test edit must land in its mapped standalone twin in the same worker, modulo only module/import/access-control differences required by the package split. New paired files require that worker to update `TREE_MAPPINGS`, `EXPECTED_GROUP_COUNTS`, and the convergence README; the current mapping/count seams are `tools/hydrangea-convergence/check.py:15-89,882-1221,1497` and `tools/hydrangea-convergence/README.md:54-69,132`.

Workers inspect only their owned diff, preserve sibling changes, and report exact commands and failures. The convergence and purity gates are mandatory after every worker. Do not commit. Slice 2 is complete only when both trees build, all named portable tests pass, the macOS-only integration checks pass, legacy hashes/fixtures are unchanged, generic restore excludes nil-session roots, and no later-slice literal or DTO field has landed.
