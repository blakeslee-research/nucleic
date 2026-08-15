# Phase 4 implementation blueprint — Hydrangea transfer engine

## Review amendments

Adversarial review against the supplied `d27bd75a0` tree (the relevant files remain byte-identical
at the shared-branch HEAD inspected on 2026-08-15) found **no fatal wire-format break**, but found
seven executable defects in the staging/projection details.  The body below is amended in place;
this section records why:

1. **The v1 decode claim is valid only at the decoded-offer boundary.** `ClientMsg` decodes the
   complete `TransferOffer` before `SessionTransferImporter.receiveOffer` reaches its line-67
   format guard.  Safety therefore comes from keeping every pre-gate value v1-decodable, not from
   the guard running first.  The additive `backendPayloadItems` field is ignored by the shipped v1
   keyed decoder and `.backendPayload` never appears in `knownItems`.  Conversely, a v1 offer fixes
   the whole reply dialect to legacy kinds: a v2 destination may not put `.backendPayload` into
   `resumeFrom`, `alreadyHaveItems`, or `TransferChunkAck` for that transfer.  The frozen-v1 test
   decodes the real envelope shape in JSON and CBOR before invoking a v1 importer fake; a hand-made
   `.unsupportedFormat` error is not evidence.
2. **Stage W did not compile after the tolerant-kind conversion.** The current importer has an
   exhaustive `fileName(for:)` switch over the three-case enum.  A raw-string struct is open and
   requires a fail-closed default.  Stage W now includes the monorepo importer and its focused
   tests, rejects unknown/backend kinds before path construction until Stage D installs opaque
   handling, and runs the standalone package as well as the root protocol/transfer filters.
3. **The transfer-record frozen key was not actually pinned by its ABI vector.** The current
   `transferOffer` fixture record omits `hydrangeaOriginDeviceID`; the existing start-chat fixture
   cannot protect the separate `SessionTransferRecord.CodingKeys`.  The already-changing offer
   pair now carries the origin and pins both `"covalenceOriginDeviceID"` and the legacy dual-emitted
   `"carbonOriginDeviceID"`, so the four-pair fixture budget remains unchanged.
4. **Revisioned events alone cannot safely project a writer claim into `AppStore`.** The earlier
   delegate-owned insert/remove could remove the projection during restore/finalize before the
   authority released the writer, while an event was still queued.  A required internal
   `HydrangeaTransferClaimProjection` port now publishes the post-acquire snapshot before detach
   and the post-release snapshot only after writer release.  Events are a redundant UI/diagnostic
   mirror, never the safety path; committed-but-unconfirmed never publishes a release.
5. **The permanent transport port reused the legacy selector-helper name.** That contradicted the
   demolition grep and would leave an apparent caller after selector retirement.  The route-blind
   port is now `openChannel(to:)`; its permanent implementation performs identity/capability checks
   directly on the committed client runtime, while only the temporary compatibility adapter calls
   `HydrangeaClientCompatibilityLease.openTransferChannelIfCapable`.
6. **Stages C and P could not be independent green commits.** Monorepo node files can refer to the
   refactored transfer types inside `NucleicCore`, but their already-mapped HydrangeaNode twins
   cannot compile against those types until the new `HydrangeaTransfer` target exists.  C is now an
   uncommitted monorepo-green checkpoint inside one atomic **CP** stage; P immediately creates the
   target, updates the twins and convergence manifest, and only then may the CP commit be made.
   Stage D no longer edits public node configuration or its twins prematurely.  A required-member
   ledger below enumerates every current constructor/conformer, including test fakes.
7. **The package graph omitted a direct test dependency after deleting the transfer shim.**
   `HydrangeaNodeTestSupport` names `TransferChannel` and `TransferReply`; those declarations stop
   belonging to HydrangeaMesh in CP.2.  `HydrangeaNodeTests` now adds a direct
   `HydrangeaTransfer` dependency/import and its exact import-collapse pin, rather than relying on
   a transitive target dependency Swift does not expose.

Confirmed evidence retained by the implementation verifier: both protocol copies synthesize the
same keyed offer decode; both envelope copies eagerly decode known transfer payloads; both
`SyncClient` copies mirror all five host replies; the importer guard is first in `receiveOffer` but
necessarily post-decode; the current corpus has exactly the ten transfer discriminator pairs plus
the welcome carrier; `resumeFrom` is the frozen flat `["transcript",1]` JSON shape; the 17 actual
`transferringSessions.contains` expressions (including lock guards 8284 and 8909) match the list in
§3.3 despite the explorer's “18” label; the detach and three durability revalidations remain at
18681 and 17042/17045/17058; inbound activation is already one GRDB transaction while source
tombstone/state is not and must become one; convergence is currently 207/207 and 207 + 12 + 4 =
223; and a clean scratch-container run reconfirmed the standalone baseline at **611 tests / 69
suites**.  Twelve-plus anchors were spot-checked rather than trusted by line number alone:
`TransferMessages.swift` 17/22/236/269/329/355, `SessionTransferImporter.swift` 61/67,
`ConnectionHandler.swift` 475–499, `AppStore.swift` 8284/8909/17042/17045/17058/18681, and
`GRDBMetadataStore.swift` 606/651/664.

Status: design only, for `hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §5.4.  This scratch file is
not a product artifact and must never be committed.

Ground truth: branch state originally supplied as `d27bd75a0`, plus the two exhaustive explorer
reports captured for that tree.  The worktree advanced through shared-branch merges while this
blueprint was being written; no product file was modified here.  A fresh read-only baseline run
on 2026-08-15 passed the standalone package at **611 tests / 69 suites**.  The convergence gate
passed **207/207** with 13 documented exclusions.  Post-Phase-3 reference baselines remain
`NucleicHydrangeaTests` 144/20 and Darwin lifecycle+rollout 24; remeasure them immediately before
implementation.

## 0. Binding decisions and exit criteria

1. **Refactor in place, then copy.** Refactor `Sources/NucleicCore/Transfer/` and its live app/node
   callers first.  The refactored monorepo path, including its DTO delegate, node-mediated claim,
   and node-owned run loop, must pass its existing tests before `HydrangeaTransfer` is created.
   The package target is then a byte-convergent copy.  There is no period in which a knowingly
   divergent package copy is accepted.
2. **Hard transfer format v2.** Every newly initiated offer uses
   `SessionTransferFormat.version == 2`.  A v2 source never emits a v1 offer and there is no new
   capability flag.  A v1 destination decodes the additive offer, reaches its existing
   `offer.formatVersion <= supported` guard, and replies `.unsupportedFormat`.
3. **Upgrade message is source-owned.** An old destination's reject text is itself old and generic,
   so the v2 source must replace the text for `.unsupportedFormat` with exactly:
   `"Update Nucleic on the destination Mac, then try the transfer again."`  Menus, single move,
   bulk hand-off, auto-rebalance diagnostics, and remotely requested transfer all surface that
   message.  Never trust the old peer's free-form message for this reason.
4. **Convert `TransferItemKind` to the tolerant struct pattern now.** It becomes the same explicit
   `RawRepresentable`-struct shape as `TransferRejectReason`, with custom single-value coding and
   static values `.bundle`, `.transcript`, `.nativeTranscript`, and `.backendPayload`.  This is
   justified for future v2+ additions, but it does *not* make an already-shipped v1 enum decoder
   tolerant.  Therefore a v2 offer never places `.backendPayload` in `knownItems`; opaque
   descriptors ride a new additive offer field and the new kind appears only in chunks sent after
   a v2 accept.  Existing values still encode as the identical JSON/CBOR string.  Pinned tests must
   prove `"bundle"`, `"transcript"`, and `"nativeTranscript"` and the legacy flat
   `resumeFrom:["transcript",1]` representation are unchanged.
5. **Claim ownership rides the existing selector.** Under `.replicationProducer` one claim
   authority owned by `HydrangeaNode` arbitrates both durability reads and transfer writers.
   Under `.client`/`.server`, one compatibility authority arbitrates the byte-equivalent app
   producer and the same transfer engine.  There is never a separately flaggable claim and never
   two active authorities.  Selector retirement deletes the compatibility authority and adapter.
6. **Keep the durable half in GRDB in Phase 4.** The live claim moves to the node, but
   `SessionTransferLock` remains backed by the GRDB `session_transfer` row through a DTO-only
   `HydrangeaTransferPersistence` port.  This preserves two indispensable single transactions:
   source session tombstone + lock `.tombstoned`, and destination session insert + lock
   `.activated`.  A separate `hydrangea/transfer/` journal in this phase would create a crash
   window with two stores and is rejected.  §6/§8.3 must later import/dual-write this port before
   GRDB is retired.  The node bootstraps its in-memory claim authority from `allActiveTransfers()`
   before the durability producer starts.
7. **Importer hosting follows ownership.** The four inbound transfer verbs and the remotely
   requested source move branch in `HydrangeaServerBridgeAdapter` on `durabilityIsNodeOwned`, just
   like the lock trio.  `.replicationProducer` calls the node-owned importer/engine directly;
   compatibility routes forward to the app-owned engine.  `ConnectionHandler` retains the
   detached `Task` around `requestSessionTransfer`, so a whole move can never stall that
   connection's message loop or pings.
8. **Nil delegate is a supported profile.** `Delegates.transferPayloads == nil` masks both
   transfer capabilities false, makes public source operations throw `.unavailable`, rejects a
   stray inbound offer with `.transferUnavailable`, and leaves diagnostics/recovery readable.
   No force-cast, precondition, or implicitly constructed app delegate is permitted.

Phase exit requires: the monorepo refactor green before copying; the package and monorepo twins
green; convergence 0 drift; reviewed v2 ABI fixture diffs only; all rows in §7 below verified; and
the live two-Mac gap explicitly retained as residual risk if physical hardware is unavailable.

## 1. Wire format v2

### 1.1 Exact public wire additions

`Sources/NucleicProtocol/Sync/TransferMessages.swift` and
`hydrangea/Sources/HydrangeaProtocol/Sync/TransferMessages.swift` change together, byte-convergent.
No `ClientMsg`, `HostMsg`, `ProtocolJSON` discriminator, envelope key, capability, or
`SyncClient.Event` case is added.

```swift
public enum SessionTransferFormat {
    public static let version = 2
}

public struct TransferItemKind: RawRepresentable, Codable, Sendable,
                                Equatable, Hashable, CaseIterable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let bundle = Self(rawValue: "bundle")
    public static let transcript = Self(rawValue: "transcript")
    public static let nativeTranscript = Self(rawValue: "nativeTranscript")
    public static let backendPayload = Self(rawValue: "backendPayload")
    public static let allCases: [Self] = [.bundle, .transcript, .nativeTranscript, .backendPayload]

    // Explicit single-value implementation; never synthesize {"rawValue":...}.
    public init(from decoder: Decoder) throws
    public func encode(to encoder: Encoder) throws
}

public struct TransferBackendPayloadDescriptor: Codable, Sendable, Equatable {
    public let itemID: String
    public let backendID: BackendID
    public let payloadVersion: Int
    public let metadata: Data
    public let restoresBackendSession: Bool
    public let byteCount: Int
    public let sha256: String
    public let chunkCount: Int
}

public struct TransferBackendPayloadResume: Codable, Sendable, Equatable {
    public let itemID: String
    public let nextChunkIndex: Int
}

// Additive raw-string reason; no representative reject fixture changes.
public extension TransferRejectReason {
    static let transferUnavailable = Self(rawValue: "transferUnavailable")
    static let unsupportedFormatSourceMessage =
        "Update Nucleic on the destination Mac, then try the transfer again."
}
```

All stored properties have explicit `CodingKeys` with the spellings above.  The opaque `metadata`
is backend-defined bytes (base64 in JSON), not an SDK-interpreted dictionary; `payloadVersion`
versions those bytes and payload content as one backend contract.  Limits enforced before accept:
1...64 opaque items, ASCII safe-component `itemID` of 1...128 bytes, `payloadVersion > 0`, metadata
at most 64 KiB/item, nonnegative sizes, positive `chunkCount`, and no duplicate `itemID`.

Add these fields with hand-written, omission-preserving coding:

```swift
// TransferOffer
public let backendPayloadItems: [TransferBackendPayloadDescriptor]
// init default []; decoder decodeIfPresent ?? []; encoder omits when empty.

// TransferAccept
public let backendPayloadResume: [TransferBackendPayloadResume]
public let skippedBackendPayloadItemIDs: [String]
// init defaults []; decoder decodeIfPresent ?? []; encoder omits when empty.

// TransferChunk and TransferChunkAck
public let itemID: String?
// default nil, decodeIfPresent, encodeIfPresent.
```

`TransferItemDescriptor` stays exactly the four existing fields.  `TransferOffer.knownItems`
continues to contain only `.transcript` and legacy `.nativeTranscript`; the bundle descriptor still
rides chunks.  V2 opaque payloads live only in `backendPayloadItems`.  Consequently a shipped v1
destination's keyed decoder ignores that unknown field and decodes every enum value it sees
*before* the importer is called; because those values are all legacy, the importer then cleanly
rejects `formatVersion:2`.  The format gate is not, and cannot be, a pre-decode gate.  After a v2
destination accepts, opaque chunks use
`kind:.backendPayload,itemID:<descriptor.itemID>` and the ack must echo both.  Built-in chunks keep
`itemID == nil`, preserving their bytes.

The existing `TransferAccept.resumeFrom: [TransferItemKind:Int]` remains on the wire unchanged and
continues encoding as a flat alternating array.  It is used only for the three legacy item kinds.
Opaque resume uses the explicit, canonically itemID-sorted `backendPayloadResume` array, avoiding a
second dictionary shape and allowing N opaque items.  A `nextChunkIndex == chunkCount` means the
destination already has the complete verified item.  `skippedBackendPayloadItemIDs` means the
destination cannot or chooses not to host that best-effort item; it is not conflated with already
having its bytes.

The offer version fixes the reply dialect for the lifetime of the transfer.  For an inbound v1
offer, a v2 importer may use a synthetic opaque descriptor *internally* to batch-resolve the legacy
native transcript, but every response remains v1-decodable: `resumeFrom` and `alreadyHaveItems`
contain only legacy kinds, the source sends `.nativeTranscript`, and its ack echoes
`.nativeTranscript` with no `itemID`.  Only a recorded v2 offer can lead to a backend-payload
resume entry, backend-payload chunk, or backend-payload ack.  `TransferAccept` and
`TransferChunkAck` have no independent format gate, so this per-transfer dialect invariant is
load-bearing and receives a frozen-v1 source decoder test through both `HostMsg` and
`SyncClient.Event` paths.

### 1.2 Integrity, staging, and resume rules

- The descriptor's SHA-256 covers payload bytes only.  Metadata is authenticated by the E2EE
  envelope and is also persisted verbatim in `staged-session.json`.
- On the first chunk and every resumed chunk, destination lookup is by `(transferID,itemID)` and
  the repeated `chunkCount`/`sha256` must equal the offer descriptor.  A mismatch is
  `.verificationFailed`; a chunk for an unaccepted/skipped/unknown ID is rejected.
- Whole-file SHA-256 is checked before marking an opaque item complete, exactly as for transcript
  and bundle.  Resume cursor is derived from the persisted file length/chunk ledger, never trusted
  merely because the source proposed it.
- File names are `backend-<itemID>.payload` after the safe-component check.  No backend metadata is
  interpolated into a path.
- `restoresBackendSession` is generic SDK semantics.  The imported
  `SessionTransferRecord.backendSessionID` survives only if at least one such payload was accepted,
  verified, and placed.  Otherwise the staged activation DTO sets it to nil and transcript header
  rewriting takes the fresh-context fallback.  Caches with the flag false never control resume.
- `.nativeTranscript` remains readable for v1 inbound/recovery compatibility, but a v2 source
  enumerates today's native transcript as an opaque payload (`payloadVersion:1`, backend ID,
  backend-defined metadata, `restoresBackendSession:true`).  There is no v2 source downgrade.

### 1.3 Deliberate ABI fixture review

The ABI corpus directory remains `protocol-abi/v1`: that is the envelope ABI corpus, not the
session-transfer subprotocol version.  Regenerate only through `NUCLEIC_UPDATE_PROTOCOL_ABI=1`,
run for both test targets, and review these exact changes in **both** corpora:

| Frame fixture | Intended representative change |
| --- | --- |
| `client/transferOffer.{json,cbor.hex}` | `formatVersion` 1→2, one fully populated `backendPayloadItems` entry, and a record origin pinning both `covalenceOriginDeviceID` and `carbonOriginDeviceID` |
| `client/transferChunk.{json,cbor.hex}` | representative opaque chunk: `kind:"backendPayload"` plus `itemID` |
| `host/transferAccept.{json,cbor.hex}` | retain legacy flat `resumeFrom`, add one sorted `backendPayloadResume` and one skipped ID |
| `host/transferChunkAck.{json,cbor.hex}` | echo `kind:"backendPayload"` and `itemID` |

That is eight files in `fixtures/protocol-abi/v1/` and the same eight under
`hydrangea/fixtures/protocol-abi/v1/` (16 generated files total).  The other seven transfer frame
pairs/obligations in each corpus — `transferCommit`, `transferCancel`, `requestSessionTransfer`,
`transferReject`, `transferReady`, `transferCommitted`, plus the unchanged `welcome` capability
carrier — must have zero byte drift.  This reconciles the inventory's eleven transfer-related ABI
obligations with the ten transfer discriminators it enumerates (five client + five host): the
eleventh is the frozen welcome/capability carrier, not another transfer verb.  The ABI-vector
constructors in both `ProtocolABIFixtureTests.swift` copies change in the same commit.  Add a
separate pinned legacy-kind test so the intentional v2 fixture updates cannot hide a raw-value
encoding regression.

The `SessionTransferRecord` property remains named `hydrangeaOriginDeviceID` in Swift, encoded at
the frozen key `"covalenceOriginDeviceID"`, with the existing `"carbonOriginDeviceID"` fallback and
dual emit untouched.  The representative transfer-offer constructor sets a non-nil origin so both
keys are present in its JSON and CBOR vectors.  No fixture updater is allowed to rewrite either
key; the start-chat origin fixture is additional evidence, not a substitute for this record pin.

## 2. Public delegate and DTO contract

Every public DTO below is `Codable, Sendable, Equatable`, declares explicit stable `CodingKeys`,
and receives a pinned sorted-key/ISO-8601 JSON test in both DTO-test twins.  Arrays that represent
sets are canonicalized at initialization and decoding: base SHAs lexicographically unique,
payloads/destination decisions by `itemID`, and diagnostics by `(createdAt,transferID)`.  Duplicate
payload decisions collapse fail-closed to `.skip`; a missing decision is also `.skip`, never an
implicit destination.

### 2.1 Source lease DTOs

```swift
public enum TransferSourceEligibility: String, Codable, Sendable, Equatable {
    case eligible, rejected, unavailable
}

public struct TransferSourceLeaseRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let destinationDeviceID: String
    public let requestedAt: Date
}

public struct TransferSourceWorktreeFacts: Codable, Sendable, Equatable {
    public let projectRoot: URL
    public let worktree: URL
    public let branch: String
    public let baseSHA: String
    public let branchTipSHA: String
    public let availableBaseSHAs: [String]
}

public struct TransferTranscriptSource: Codable, Sendable, Equatable {
    public let sourceURL: URL
    public let headerVersion: Int
}

public struct TransferBackendPayloadSource: Codable, Sendable, Equatable {
    public let itemID: String
    public let backendID: BackendID
    public let payloadVersion: Int
    public let metadata: Data
    public let restoresBackendSession: Bool
    public let sourceURL: URL
}

public struct TransferPayloadInventory: Codable, Sendable, Equatable {
    public let transcript: TransferTranscriptSource
    public let backendPayloads: [TransferBackendPayloadSource]
}

public enum TransferQuiesceDisposition: String, Codable, Sendable, Equatable {
    case committedWithoutMerge
}

public struct TransferSourceQuiesceProof: Codable, Sendable, Equatable {
    public let leaseID: UUID
    public let sessionID: SessionID
    public let reservedAt: Date
    public let detachedAt: Date
    public let committedAt: Date
    public let committedHeadSHA: String
    public let disposition: TransferQuiesceDisposition
}

public struct TransferSourceLease: Codable, Sendable, Equatable {
    public let formatVersion: Int       // DTO format, initially 1
    public let leaseID: UUID
    public let transferID: String
    public let record: SessionTransferRecord
    public let project: ProjectDescriptor
    public let worktree: TransferSourceWorktreeFacts
    public let payloads: TransferPayloadInventory
    public let stagingRoot: URL
    public let quiesce: TransferSourceQuiesceProof
}

public struct TransferSourceLeaseAcquisition: Codable, Sendable, Equatable {
    public let eligibility: TransferSourceEligibility
    public let rejectionReason: TransferRejectReason?
    public let message: String?
    public let lease: TransferSourceLease?
}
```

Only `.eligible` may carry a lease; rejected/unavailable never do.  The app conformance performs
eligibility, descriptor construction, detach, worktree finalization, HEAD/identity probing, and
payload enumeration in one batch-shaped call.  Its main-actor implementation has this load-bearing
shape: revalidate against the already-published writer claim → detach observer/projector/
controller/summary/open-session **without any suspension** → only then await
`worktrees.finalize(.auto("nucleic: transfer snapshot"), onCommit:nil)`.  The proof records the HEAD
that resulted and can express only `committedWithoutMerge`; a failed finalization is a rejected
acquisition and restores before returning.  This intentionally removes today's `try?` quiesce.

The engine has already won the node writer claim before it calls the delegate, so the actor hop to
this method is not an unprotected await.  Conversely, no claim is acquired after detach.

Three release outcomes remain genuinely distinct and have separately pinned tagged encodings:

```swift
public struct TransferSourceRestore: Codable, Sendable, Equatable {
    public let failureCode: String
    public let message: String
}
public struct TransferSourceFinalize: Codable, Sendable, Equatable {
    public let destinationDeviceID: String
    public let tombstonedAt: Date
    public let confirmedAt: Date
}
public struct TransferSourceCommittedButUnconfirmed: Codable, Sendable, Equatable {
    public let destinationDeviceID: String
    public let tombstonedAt: Date
    public let lastFailure: String
}
public enum TransferSourceReleaseOutcome: Codable, Sendable, Equatable {
    case restore(TransferSourceRestore)
    case finalize(TransferSourceFinalize)
    case committedButUnconfirmed(TransferSourceCommittedButUnconfirmed)
}
public struct TransferSourceLeaseRelease: Codable, Sendable, Equatable {
    public let leaseID: UUID
    public let transferID: String
    public let sessionID: SessionID
    public let outcome: TransferSourceReleaseOutcome
}
```

`.restore` reattaches and republishes the live session, then permits claim/lock removal.
`.finalize` performs the idempotent moved-summary/feed/mirror-landing/controller/container teardown
and then permits source worktree discard and claim/lock removal.  `.committedButUnconfirmed`
performs the same inert teardown but explicitly does **not** permit journal or claim removal; a
later confirmed recovery invokes idempotent `.finalize`.  No `Bool success`, optional error, or
two-case result may replace this enum.

### 2.2 Destination DTOs

```swift
public struct TransferDestinationProject: Codable, Sendable, Equatable {
    public let projectID: ProjectID
    public let root: URL
    public let defaultBranch: String
    public let worktreeBase: URL
    public let transcriptsRoot: URL
}

public enum TransferDestinationProjectResolution: Codable, Sendable, Equatable {
    case resolved(TransferDestinationProject)
    case projectNotFound
}

public struct TransferDestinationProjectRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sourceDeviceID: String
    public let descriptor: ProjectDescriptor
}

public struct TransferPayloadDestinationBatchRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sourceDeviceID: String
    public let record: SessionTransferRecord
    public let project: TransferDestinationProject
    public let worktree: URL
    public let items: [TransferBackendPayloadDescriptor]
}

public enum TransferPayloadDestinationDisposition: String, Codable, Sendable, Equatable {
    case receive, skip
}

public struct TransferPayloadDestinationDecision: Codable, Sendable, Equatable {
    public let itemID: String
    public let disposition: TransferPayloadDestinationDisposition
    public let destinationURL: URL?
    public let message: String?
}

public struct TransferPayloadDestinationBatchResult: Codable, Sendable, Equatable {
    public let decisions: [TransferPayloadDestinationDecision]
}
```

`resolveDestinationProject` returns this DTO or `.projectNotFound`, never `Project`.  The importer
derives the destination worktree path from `worktreeBase` and the validated `nucleic/<slug>` branch.
It calls `resolvePayloadDestinations` **once**, at accept time, with every opaque item.  Exactly one
canonical decision per item is required; `receive` requires a file URL, and any invalid/missing
answer becomes `skip`.  There is never one callback per item or chunk.  For inbound v1
`.nativeTranscript`, the importer creates one synthetic descriptor (`itemID:"nativeTranscript"`,
`payloadVersion:1`, `restoresBackendSession:true`) and uses the same batch edge.

The SDK persists a DTO, not an app `Session`:

```swift
public struct TransferStagedWorktree: Codable, Sendable, Equatable {
    public let path: URL
    public let branch: String
    public let baseSHA: String
}

public struct TransferStagedPayload: Codable, Sendable, Equatable {
    public let descriptor: TransferBackendPayloadDescriptor
    public let destinationURL: URL?
    public let disposition: TransferPayloadDestinationDisposition
    public let verified: Bool
}

public struct TransferStagedSessionManifest: Codable, Sendable, Equatable {
    public let manifestVersion: Int     // initially 1
    public let transferID: String
    public let sourceDeviceID: String
    public let record: SessionTransferRecord
    public let project: TransferDestinationProject
    public let worktree: TransferStagedWorktree
    public let transcriptURL: URL
    public let payloads: [TransferStagedPayload]
    public let effectiveBackendSessionID: String?
    public let nativeTranscriptPath: String?
    public let revertEpoch: UInt64
    public let stagedAt: Date
}

public enum TransferImportedSessionStatus: String, Codable, Sendable, Equatable {
    case idle, awaitingInput
}

public struct TransferDestinationActivation: Codable, Sendable, Equatable {
    public let manifest: TransferStagedSessionManifest
    public let status: TransferImportedSessionStatus
    public let activatedAt: Date
}

public enum TransferDestinationDiscardReason: String, Codable, Sendable, Equatable {
    case sourceCancelled, staleStaging, verificationFailed, userDiscardedRecovery
}

public struct TransferDestinationDiscard: Codable, Sendable, Equatable {
    public let manifest: TransferStagedSessionManifest
    public let reason: TransferDestinationDiscardReason
    public let discardedAt: Date
}

public struct TransferRecoverableInboundTransfer: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let title: String
    public let sourceDeviceID: String
    public let projectID: ProjectID
    public let stagedAt: Date
    public let manifest: TransferStagedSessionManifest
}
```

`staged-session.json` becomes the canonical sorted-key encoding of
`TransferStagedSessionManifest`.  Recovery never decodes `Session`.  Activation persistence maps
the DTO to the app row and atomically advances the lock; the delegate then idempotently adopts the
already-durable session into controller/summary/UI state.  Discard is the inverse edge for both an
ordinary cancel and the stranded-arrival UI and owns removal of app paths named by the manifest.

### 2.3 Exact delegate surface and responsibility mapping

```swift
public protocol HydrangeaTransferPayloadDelegate: Sendable {
    func acquireTransferSourceLease(
        _ request: TransferSourceLeaseRequest
    ) async -> TransferSourceLeaseAcquisition

    func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async

    func resolveTransferDestinationProject(
        _ request: TransferDestinationProjectRequest
    ) async -> TransferDestinationProjectResolution

    func resolveTransferPayloadDestinations(
        _ request: TransferPayloadDestinationBatchRequest
    ) async -> TransferPayloadDestinationBatchResult

    func activateTransferredSession(_ activation: TransferDestinationActivation) async
    func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws
}
```

This covers all eight §3.3 responsibilities: session/project production (acquire result), quiesce
and detach (acquire transaction), restore/finalize (three-case release), backend artifact
enumeration (payload inventory in the acquisition), project resolution, batch payload placement,
activation, and discard.  No live `Session`, `Project`, `Worktree`, `SessionMetadataStore`,
`WorktreeManaging`, controller, or closure-valued environment crosses this protocol.

`HydrangeaNode.Delegates` adds
`public var transferPayloads: (any HydrangeaTransferPayloadDelegate)?` and both initializers add a
trailing defaulted `transferPayloads: ... = nil`.  Existing observation-only adopters remain source
compatible.  Required transactional methods on the protocol have no permissive defaults; nil at
the bundle level is the only way to say transfer is unavailable.

The mirror fast path is removed from the public delegate.  `HydrangeaTransferEngine.Dependencies`
has a package-internal `HydrangeaTransferMirrorSource` that can return a complete mirrored
transcript.  Until Phase 5, the node's temporary compatibility implementation reaches the existing
mirror store; it is deleted when `HydrangeaMirror` lands.  The payload delegate never sees that
query.

### 2.4 Persistence and repository ports

The engine replaces app stores/managers with DTO-only, package-internal collaborators:

```swift
public protocol HydrangeaTransferPersistence: Sendable {
    func beginTransfer(_ lock: SessionTransferLock) async throws
    func updateTransferState(
        transferID: String, to state: SessionTransferState, at: Date
    ) async throws
    func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws
    func activateDestination(_ activation: TransferDestinationActivation) async throws
    func clearTransfer(transferID: String) async throws
    func transfer(transferID: String) async throws -> SessionTransferLock?
    func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock?
    func allActiveTransfers() async throws -> [SessionTransferLock]
}

public struct TransferSourceTombstoneRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let destinationDeviceID: String
    public let tombstonedAt: Date
}

package protocol HydrangeaTransferRepository: Sendable {
    func createBundle(_ request: TransferBundleRequest) async throws -> URL
    func destinationFacts(_ request: TransferDestinationRepositoryRequest) async
        -> TransferDestinationRepositoryFacts
    func stageWorktree(_ request: TransferStageWorktreeRequest) async throws
        -> TransferStagedWorktree
    func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws
}

public struct TransferBundleRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let projectRoot: URL
    public let worktree: URL
    public let branch: String
    public let haveSHAs: [String]
    public let destinationURL: URL
}
public struct TransferDestinationRepositoryRequest: Codable, Sendable, Equatable {
    public let projectRoot: URL
    public let branch: String
    public let availableBaseSHAs: [String]
}
public struct TransferDestinationRepositoryFacts: Codable, Sendable, Equatable {
    public let branchExists: Bool
    public let presentSHAs: [String]
}
public struct TransferStageWorktreeRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let projectRoot: URL
    public let bundleURL: URL
    public let branch: String
    public let baseSHA: String
    public let destinationURL: URL
}
public struct TransferDiscardWorktreeRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let projectRoot: URL
    public let worktree: TransferStagedWorktree
}
```

The four repository request/result structs contain only URLs, branch/base/tip SHAs, project ID,
and bundle URL and are Codable/Sendable with pinned coding.  The Nucleic adapter delegates to the
single existing `WorktreeManaging` actor, preserving structural serialization; it does not create
a second `GitWorktreeManager`.  The standalone target supplies a portable GitRunner-backed
implementation used by `HydrangeaTransferTests`.  `TransferGitProbe` remains dual-homed exactly as
today because its non-transfer callers remain; the package uses the existing HydrangeaCore shim.

`GRDBHydrangeaTransferPersistence` maps the DTOs to the legacy app row.  Change GRDB so
`tombstoneSource` updates the session moved/archive columns and lock `.tombstoned` in one writer
transaction; `activateDestination` inserts the mapped session and advances `.activated` in one
writer transaction.  This is why the Phase-4 durable port stays GRDB-backed.  All other state
transitions remain idempotent by transferID.  §6 later replaces the adapter only after an
upgrade→downgrade→upgrade test proves equivalent transaction/recovery semantics.

## 3. Claim design — writer versus durability readers

### 3.1 Authority API

`transferringSessions` is replaced by a real arbitration actor plus a synchronous app projection:

```swift
package actor HydrangeaTransferClaimAuthority {
    package func bootstrap(from locks: [SessionTransferLock])
        -> HydrangeaTransferClaimSnapshot

    package func acquireDurabilityCapture(
        sessionIDs: [SessionID]
    ) -> HydrangeaDurabilityCaptureLease
    package func releaseDurabilityCapture(_ lease: HydrangeaDurabilityCaptureLease)

    package func acquireTransfer(
        sessionID: SessionID, transferID: String
    ) async throws -> (HydrangeaTransferClaimLease, HydrangeaTransferClaimSnapshot)
    package func releaseTransfer(_ lease: HydrangeaTransferClaimLease)
        -> HydrangeaTransferClaimSnapshot

    package func snapshot() -> HydrangeaTransferClaimSnapshot
}

public struct HydrangeaTransferClaimSnapshot: Codable, Sendable, Equatable {
    public let sessionIDs: [SessionID]       // canonical raw-value order
    public let revision: UInt64
}

package protocol HydrangeaTransferClaimProjection: Sendable {
    /// Safety-critical publication into the app's synchronous guards. Implementations must not
    /// return until `sessionIsTransferClaimed` observes exactly this revision.
    func publishTransferClaims(_ snapshot: HydrangeaTransferClaimSnapshot) async
}
```

Capture leases are reader tokens over a canonical set of IDs; transfer leases are exclusive writer
tokens for one ID.  The actor provides FIFO writer preference: after a transfer request is queued,
new capture acquisition omits that ID, while capture readers that actor-ordered first may finish.
The transfer continuation resumes only when the existing reader count reaches zero.  Cancellation
removes the queued writer.  Tokens are one-shot and revisioned; double release is harmless and
tested.

The projection is a required engine dependency on both routes.  It is not a public app-policy
delegate: it is the DTO-only synchronous projection of node-owned fact needed by the existing
main-actor guards.  `AppStore` implements it by replacing one canonical snapshot and ignoring a
lower revision.  `HydrangeaNode.Event.transferClaimsChanged` is emitted from the same snapshot for
observers, but consuming that asynchronous event is never required for correctness.

### 3.2 Race-free choreography

Source operation order is mandatory:

1. Await capability/channel preflight while nothing is detached or claimed.
2. Ask the selected authority for the transfer writer.  The actor synchronously queues the writer,
   blocks new durability readers, and waits any reader that truly won first.  Once granted, await
   `publishTransferClaims` with the returned post-acquire snapshot **before** the delegate hop.  The
   writer is already held during this publication, so a turn that raced earlier is caught by the
   delegate's revalidation and every later app guard sees the claim before detach.
3. Persist `.offering` through `beginTransfer`.  On conflict/failure release the writer; nothing
   has detached.
4. Await `acquireTransferSourceLease`.  The actor hop is now safe because the writer already
   excludes durability and its snapshot is already synchronously projected.  In the delegate's
   first main-actor segment, revalidate and detach every app observer/controller surface without an
   await.  Then commit the worktree without merging and return the proof.
5. Package/offer/stream while holding the writer.
6. Pre-tombstone failure: delegate `.restore`; only after it returns clear persistence, release the
   writer, and synchronously publish the returned post-release snapshot.  Confirmed success:
   delegate `.finalize`, discard, clear, release, then publish.  The old claimed projection remains
   visible through the entire restore/finalize callback and cleanup tail.  Post-tombstone failure:
   delegate `.committedButUnconfirmed`, retain the `.tombstoned` row and writer, and publish no
   release snapshot.

Durability order is mandatory for both batch ticker and turn-boundary capture:

1. Build the complete DTO batch using the existing app data source.  Keep its three
   `transferring` projection revalidations during the rollback period as defense-in-depth.
2. Before touching any worktree, call `acquireDurabilityCapture` for the candidate IDs.  The
   returned lease lists only reader IDs actually granted.  Drop non-granted batch entries.
3. Hold the read lease through the complete snapshot/tick for those sessions, including the final
   git read.  Release explicitly on success, throw, and cancellation; do not hide async release in
   a fire-and-forget `defer Task`.

This closes both orderings.  If a capture is appended to the delegate batch just before a transfer
request, the authority decides: reader first means transfer waits for its completed capture; writer
first means the stale batch entry is dropped.  There is no interval in which detach has happened
but neither side knows about a claim.

### 3.3 Selector, projections, and all current readers

- `.replicationProducer`: `HydrangeaNode` constructs one authority and injects it into both
  `HydrangeaReplicationProducer`/turn-boundary capture and its `HydrangeaTransferEngine`.
- `.client`/`.server`: `AppStore` constructs one compatibility authority and injects it into both
  `compatibilityHydrangeaService` driving and the app-hosted engine.  The node authority is not
  activated.  The launch-snapshotted selector cannot switch authorities underneath a transfer;
  reset drains the producer and transfer tasks before replacement.
- `AppStore` replaces the raw set with `transferClaimSnapshot` plus
  `sessionIsTransferClaimed(_:)`.  The required projection port synchronously installs the
  authority's post-acquire snapshot before detach and its post-release snapshot after the writer is
  gone.  Delegate restore/finalize never edits the projection.  Node `transferClaimsChanged` events
  mirror the same full revisioned snapshot for UI/diagnostics only; a stale lower revision is
  ignored.
- Replace the explorer report's entire “18 reads” obligation with the helper.  Its own cited list,
  confirmed by a live `rg` at blueprint time, contains 17 distinct `contains` expressions at
  AppStore lines 3682, 7055, 8284, 8909, 12273, 17042, 17045, 17058, 18672, 18862, 18941, 18960,
  19116, 19529, 20562, 20587, and 20950; this is a report count/list discrepancy, not permission
  to omit a site.  Re-run the symbol search after concurrent changes, migrate every result, and
  require zero raw-set references.  Replace all three old writes.  The two lock-reconcile guards
  continue to treat a claimed/detached session as local and **held**.
- `allActiveTransfers()` remains the crash-durable second set used by sweeps/compression.  The
  authority bootstrap unions every active inbound/outbound lock before any durability producer
  starts.  An inbound staging lock prevents duplicate/sweep operations but has no runnable
  controller.

### 3.4 Relaunch and terminal states

Launch order is: create persistence adapter → load `allActiveTransfers` → bootstrap the selected
authority and synchronously publish its returned projection → start durability producer/server → run node-owned
`recoverInterruptedTransfers`.  Pre-tombstone outbound rows are cleared (the ordinary session row
remains live and reloadable); inbound `.staging` is discarded; inbound `.ready` becomes a recovery
view; outbound `.tombstoned` retains its writer and re-drives idempotent commit.  A
`.committedButUnconfirmed` source is archived/moved in the same GRDB transaction, so relaunch never
reconstructs its controller.  Only confirmed recovery invokes `.finalize`, discards the source
worktree, clears the row, and releases the writer.

## 4. Engine refactor and ownership

### 4.1 Exact engine surface

```swift
public struct TransferRequest: Codable, Sendable, Equatable {
    public let sessionID: SessionID
    public let destinationDeviceID: String
}
public struct TransferCompletion: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let destinationDeviceID: String
    public let tombstonedAt: Date
}
public enum TransferResult: Codable, Sendable, Equatable {
    case committed(TransferCompletion)
    case committedButUnconfirmed(TransferCompletion)
}

public enum SessionTransferError: Error, Sendable, Equatable {
    case unavailable(String)
    case rejected(TransferRejectReason, message: String)
    case disconnected(String)
    case unexpectedReply
    case alreadyTransferring(SessionID)
    case committedButUnconfirmed
}

public actor HydrangeaTransferEngine {
    public func transfer(_ request: TransferRequest) async throws -> TransferResult
    public func receiveOffer(_ offer: TransferOffer, from deviceID: String) async -> [HostMsg]
    public func receiveChunk(_ chunk: TransferChunk) async -> [HostMsg]
    public func receiveCommit(_ transferID: String) async -> [HostMsg]
    public func receiveCancel(_ transferID: String) async
    public func recoverInterruptedTransfers() async -> [TransferRecoverableInboundTransfer]
    public func activateRecoveredTransfer(_ transferID: String) async throws
    public func discardRecoveredTransfer(_ transferID: String) async throws
    public func diagnostics() async -> [TransferDiagnostic]
}

public struct TransferProgress: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let direction: TransferDirection
    public let peerDeviceID: String
    public let state: SessionTransferState
    public let itemID: String?
    public let completedBytes: Int64
    public let totalBytes: Int64
    public let updatedAt: Date
}
```

Dependencies are the optional payload delegate plus required persistence, repository, transport,
mirror-source, clock, claim-authority, and claim-projection ports.  The engine is route-blind.  The permanent
node-side transport port opens a channel directly from the committed client runtime and checks the
same learned identity/capability before returning it; it does **not** call
`HydrangeaClientCompatibilityLease.openTransferChannelIfCapable`.  The compatibility engine has a
temporary adapter over today's peer client/lease.  Selector retirement deletes that adapter and
the four lease channel methods without touching `HydrangeaTransferEngine`.

The two internal ports have these exact, deliberately small surfaces:

```swift
package protocol HydrangeaTransferTransport: Sendable {
    /// Returns nil unless the committed runtime has a learned Mac identity and both existing
    /// transfer capabilities required by the requested operation. This is not a selector helper.
    func openChannel(to deviceID: String) async -> (any TransferChannel)?
    func closeTransferChannel(to deviceID: String) async
}

package protocol HydrangeaTransferMirrorSource: Sendable {
    func completeMirroredTranscript(
        sessionID: SessionID, from deviceID: String, throughSeq: UInt64
    ) async -> URL?
}
```

`HydrangeaNode` exposes:

```swift
public func transferSession(_ request: TransferRequest) async throws -> TransferResult
public func recoverableInboundTransfers() async -> [TransferRecoverableInboundTransfer]
public func activateRecoveredTransfer(_ transferID: String) async throws
public func discardRecoveredTransfer(_ transferID: String) async throws
```

and adds `Event.transferProgress(TransferProgress)` and
`Event.transferClaimsChanged(HydrangeaTransferClaimSnapshot)`.  `TransferProgress` is a stable DTO
containing transferID, sessionID, direction, peerDeviceID, persisted state, optional itemID,
completedBytes, totalBytes, and updatedAt.  AppStore's move/bulk/rebalance methods become thin UI
callers and event folding.

### 4.2 Stored-type replacements

| Existing type held by engine | Replacement after refactor |
| --- | --- |
| `SessionHydrangeaCopy.session: Session` | `SessionTransferRecord` from `TransferSourceLease` |
| `SessionHydrangeaCopy.project: Project` | `ProjectDescriptor` + `TransferSourceWorktreeFacts.projectRoot` |
| `SessionHydrangeaCopy.worktree: Worktree` | `TransferSourceWorktreeFacts` |
| `SessionHydrangeaCopy.worktrees: WorktreeManaging` | DTO-only `HydrangeaTransferRepository` |
| coordinator `Session/Project/Worktree` | lease record, project descriptor, and worktree facts |
| coordinator `SessionMetadataStore` | `HydrangeaTransferPersistence` |
| coordinator `WorktreeManaging` | `HydrangeaTransferRepository` |
| importer `Project` | `TransferDestinationProject` |
| importer staged `Session` | `TransferStagedSessionManifest` / `TransferDestinationActivation` |
| importer `SessionMetadataStore` | `HydrangeaTransferPersistence` |
| importer `WorktreeManaging` | `HydrangeaTransferRepository` |
| importer `TransferImportEnvironment` | optional `HydrangeaTransferPayloadDelegate` plus internal mirror source |
| classifier `Session/Project` | `TransferSourceEligibilityFacts` DTO returned/revalidated during acquisition |

`SessionCopy` stages the transcript plus a canonical `[itemID:opaque source]`, then uses an
internal identity enum (`legacy(TransferItemKind)` / `backendPayload(String)`) rather than a kind-
keyed dictionary.  Stream order is bundle, transcript, legacy native if accepting v1, then opaque
item IDs lexicographically.  Coordinator ack validation becomes exact over transferID, kind,
itemID, and chunkIndex; a stray ack no longer advances the window.

`SessionTransferImporter` keeps path traversal and branch-shape validation before constructing any
URL, resolves the project once, resolves all payload destinations once, persists the DTO manifest,
and invokes activation/discard only at the two edges.  Transcript header decode/rewrite needed by
the importer becomes a small portable transfer helper over the protocol-owned header vocabulary;
it does not import the app's full `TranscriptReader`, render-index machinery, or `Session`.

### 4.3 Bridge routing and off-loop behavior

For each `HydrangeaServerBridgeAdapter` method below:

- `receiveTransferOffer`
- `receiveTransferChunk`
- `receiveTransferCommit`
- `receiveTransferCancel`

use `node.durabilityIsNodeOwned` as the existing ownership predicate.  True calls the node engine;
false calls `compatibilityBridge`.  `transferSession(_:to:)` uses the same split.  The fallback
defaults in `SyncHostBridge` remain rejecting/no-op and advertise no capability.

Do not move the surrounding `Task` in `ConnectionHandler`'s `.requestSessionTransfer` case into an
awaited bridge call.  Add a deterministic test whose transfer engine is barrier-blocked while a
ping/read verb still completes on that connection.  Offer/chunk/commit/cancel stay awaited because
each returns immediate protocol replies and their ordering is the inbound stream's ordering.

## 5. Diagnostics and coding obligations

Move `TransferDirection`, `SessionTransferState`, and `SessionTransferLock` into the refactored
transfer tree.  `SessionTransferLock` adds `Codable` and explicit keys, without renaming any field:

```swift
private enum CodingKeys: String, CodingKey {
    case transferID, sessionID, direction, peerDeviceID, state, createdAt, updatedAt
}
```

Pin its exact JSON.  Do not make unknown persisted states silently map to `.offering`; GRDB import
must reject/diagnose an unknown state rather than revive or discard under the wrong phase.

```swift
public struct TransferDiagnostic: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let direction: TransferDirection
    public let peerDeviceID: String
    public let state: SessionTransferState
    public let createdAt: Date
    public let updatedAt: Date
}
```

`HydrangeaDiagnostics` receives the transfer runtime box beside the durability box and implements
`public func transferDiagnostics() async -> [TransferDiagnostic]`, canonicalized by createdAt then
transferID.  It returns active journal rows even when `transferPayloads` is nil, so a daemon/viewer
can explain interrupted work.  Add pinned coding for the diagnostic, source/release DTOs,
destination/batch DTOs, manifest/recovery DTOs, claim snapshot, progress, public engine result,
and both new node events.

## 6. Package and convergence plan

### 6.1 Target graph

Add `HydrangeaTransfer` as a library product and target.  Dependencies:

- `HydrangeaProtocol` for wire/domain DTOs;
- `HydrangeaCore` for the existing portable `GitRunner`/`TransferGitProbe` shim;
- direct conditional `Crypto` product on Linux/Windows for streamed SHA-256.

`HydrangeaTransfer` does **not** depend on `HydrangeaMesh`.  `TransferChannel` moves into the
transfer target, so `HydrangeaMesh` adds a dependency on and import of `HydrangeaTransfer` for
`PeerClientTransferChannel`; this folds and deletes the 27-line
`HydrangeaMesh/Support/TransferChannel.swift` shim without a cycle.  `HydrangeaNode` adds a direct
dependency on `HydrangeaTransfer` and owns the engine.  `HydrangeaNodeTests` also adds the direct
test dependency/import because `HydrangeaNodeTestSupport` names `TransferChannel`/`TransferReply`;
it may not rely on `HydrangeaMesh` transitively exposing types after the shim is deleted.  Add
`HydrangeaTransferTests` with dependencies on Transfer, Protocol, and Core.

The mapped target contains exactly these 12 files after the monorepo refactor:

1. `HydrangeaTransferClaimAuthority.swift`
2. `HydrangeaTransferDTOs.swift`
3. `HydrangeaTransferEngine.swift`
4. `HydrangeaTransferPayloadDelegate.swift`
5. `HydrangeaTransferPersistence.swift`
6. `SessionCopy.swift`
7. `SessionTransferCoordinator.swift`
8. `SessionTransferImporter.swift`
9. `SessionTransferLock.swift`
10. `TransferChannel.swift`
11. `TransferClassifier.swift`
12. `TransferRepository.swift`

`TransferGit.swift` is deliberately not a thirteenth mapped file: the monorepo original remains
for its non-transfer callers and the existing HydrangeaCore extraction shim remains the package
home.  That dual-homing/exclusion is unchanged and documented more precisely.

The mapped test target contains exactly four files:

1. `HydrangeaTransferClaimRaceTests.swift`
2. `HydrangeaTransferDTOCodingTests.swift`
3. `SessionTransferTests.swift`
4. `TransferRepositoryTests.swift`

The loopback suite uses temp repos and the portable repository implementation; no GRDB, AppKit, or
Darwin types may enter `HydrangeaTransferTests`.

### 6.2 Exact `check.py` changes

Add:

```python
TRANSFER_FILES = (
    "HydrangeaTransferClaimAuthority.swift",
    "HydrangeaTransferDTOs.swift",
    "HydrangeaTransferEngine.swift",
    "HydrangeaTransferPayloadDelegate.swift",
    "HydrangeaTransferPersistence.swift",
    "SessionCopy.swift",
    "SessionTransferCoordinator.swift",
    "SessionTransferImporter.swift",
    "SessionTransferLock.swift",
    "TransferChannel.swift",
    "TransferClassifier.swift",
    "TransferRepository.swift",
)
TRANSFER_TEST_FILES = (
    "HydrangeaTransferClaimRaceTests.swift",
    "HydrangeaTransferDTOCodingTests.swift",
    "SessionTransferTests.swift",
    "TransferRepositoryTests.swift",
)
TRANSFER_RENAMES = PROTOCOL_RENAMES + (
    ("HydrangeaCore", "NucleicCore"),
    ("HydrangeaTransfer", "NucleicCore"),
)
```

Add two `TREE_MAPPINGS`:

```python
TreeMapping(
    "transfer sources",
    "hydrangea/Sources/HydrangeaTransfer",
    "Sources/NucleicCore/Transfer",
    TRANSFER_FILES,
    monorepo_ignored=("TransferGit.swift",),
    module_renames=TRANSFER_RENAMES,
),
TreeMapping(
    "transfer tests",
    "hydrangea/Tests/HydrangeaTransferTests",
    "Tests/NucleicCoreTests",
    TRANSFER_TEST_FILES,
    module_renames=TRANSFER_RENAMES,
    scan_monorepo_root=False,
),
```

Add exact expected counts `"transfer sources": 12` and `"transfer tests": 4`.  The expected gate
total becomes **223** (207 + 12 + 4), assuming no unrelated mapping changes land first; recompute
from the manifest at implementation time and explain any different starting total.

Remove `Support/TransferChannel.swift` from mesh `hydrangea_ignored`, delete its
`DELIBERATE_EXCLUSIONS` entry, and delete the file.  Retain the TransferGit exclusion, expanding its
text to state that the transfer mapping ignores the monorepo origin because non-transfer callers
still require it.  With no unrelated exclusion changes, the documented-exclusion count therefore
moves **13 → 12**: TransferChannel is resolved into the mapped target; TransferGit remains a
genuine extraction shim and is not double-counted as a newly mapped transfer source.  Add exact
pinned import-collapse differences (not broad normalization) for:

- `HydrangeaMesh/PeerClient.swift`'s new `import HydrangeaTransfer` versus no self-import in
  NucleicCore;
- each transfer source that imports HydrangeaCore versus the collapsed NucleicCore source;
- HydrangeaNode client/runtime/engine files that directly import HydrangeaTransfer versus their
  collapsed NucleicCore twins;
- HydrangeaNode test-support/import blocks that directly name `TransferChannel`, `TransferReply`,
  engine DTOs, or claim DTOs versus their collapsed NucleicCore twins;
- the transfer test import block (`HydrangeaProtocol` + `HydrangeaCore` + `@testable
  HydrangeaTransfer` versus `NucleicProtocol` + `@testable NucleicCore`).

Each pin names one exact import block and reason; never teach the global normalizer to delete
arbitrary self-imports.  `Sync/TransferMessages.swift` remains covered by `PROTOCOL_FILES`, so the
wire commit already proves its two copies converge.

## 7. Invariant-preservation table

The implementation verifier must walk every row.

| ID | Invariant after Phase 4 | Enforcement / acceptance pin |
| --- | --- | --- |
| C1.1 | Five source→destination client verbs retain tags and envelope keys | Unchanged `MessageEnvelope`/`ProtocolJSON`; ABI fixtures for offer/chunk/commit/cancel/request |
| C1.2 | Five destination→source host replies retain tags and keys | Unchanged envelope; ABI fixtures for accept/reject/ready/committed/chunkAck |
| C1.3 | Every host reply still mirrors to a `SyncClient.Event` | Existing event switch unchanged; `PeerTransferChannelTests` remains unedited acceptance pin |
| C1.4 | Pure move/refactor changes no frame bytes | Pre/post ABI run; only the four explicitly listed v2 representative fixtures may differ |
| C1.5 | Welcome still carries the two existing transfer capability bits without a new format flag | unchanged welcome fixture; nil delegate masks the existing bits at runtime |
| C2.1 | Existing item-kind strings stay byte-identical | explicit single-value RawRepresentable coding test for all three legacy values |
| C2.2 | A v1 destination cleanly rejects a v2 offer before any unknown kind | opaque descriptors outside `knownItems`; hard format gate test returns `.unsupportedFormat` |
| C2.3 | Future unknown kinds decode without throwing in upgraded code | tolerant raw-value round-trip test |
| C2.4 | Legacy `resumeFrom` remains flat-array wire shape | pinned JSON fragment plus ABI accept fixture; opaque resume is a separate sorted array |
| C2.5 | `covalenceOriginDeviceID` remains frozen | coding/fixture assertion; legacy carbon fallback and dual emit unchanged |
| C3.1 | `canReceiveSessionTransfer` gates every source send | permanent/compat transport `open...IfCapable`; nil delegate masks false |
| C3.2 | `canTransferOnRequest` gates the remote-source verb | welcome capability and UI/menu tests unchanged plus nil-delegate test |
| C3.3 | Receiver requires control scope + Mac peer | unchanged `requireTransferPeer()` on all five inbound verbs |
| C3.4 | Remote request cannot stall pings/message loop | `ConnectionHandler` retains detached Task; barrier-based acceptance test |
| C4.1 | Backend is idle before transfer | delegate acquisition revalidates turn/provision/approval state synchronously |
| C4.2 | Worktree is committed but never merged upward | acquisition must return `.committedWithoutMerge`; repository/app adapter test checks parent unchanged |
| C4.3 | App observation is detached without a reentrant window | no-suspension delegate critical section shape test |
| C4.4 | Durability and transfer are mutually exclusive in both orderings | authority reader/writer race tests on node and compatibility routes |
| C4.5 | Durability revalidation survives migration | three app checks retained defensively; authoritative grant filters the consumed batch |
| C4.6 | All existing transfer guards see one fact | every old set read uses `sessionIsTransferClaimed`; required post-acquire/pre-detach and post-release projection barriers; revisioned snapshot tests |
| C4.7 | Claims survive relaunch and unconfirmed commit | bootstrap from active GRDB locks before producer; tombstoned recovery tests |
| C4.8 | Producer pauses through entire transfer | read grant denied from writer queue through restore/finalize; claim released last |
| C4.9 | Git structural operations share serialization | repository adapter borrows the single `WorktreeManaging` actor |
| C5.1 | Detaching a controller never releases its file locks | both reconcile guards consult claim projection and keep Held |
| C5.2 | Transfer quiesce never merges, so locks remain until content publication | proof disposition plus existing lock lifecycle acceptance tests remain unedited |
| C5.3 | Destination can re-arbitrate after the move | source claim clears only after confirmed finalize; Phase-3 remote-session predicate remains authoritative |
| C5.4 | Publication is not observation | no changes to ledger/head fence mechanics or release semantics |
| M4.1 | Tombstone precedes commit | atomic GRDB tombstone+state call occurs before `.transferCommit`; coordinator order test |
| M4.2 | At most one runnable copy on every failure edge | detached writer held precommit; durable moved row postcommit; three-state release tests |
| M4.3 | Agent memory is best effort with fresh-context fallback | skipped/failed/missing `restoresBackendSession` payload clears backendSessionID and rewrites header |
| M4.4 | Credentials never transfer | app inventory allowlist exposes transcript/resume/cache roots only; no credential/vault API in request; negative fixture test |

## 8. Test plan and measured baselines

### 8.1 Existing suites

- `SessionTransferTests.swift`: adapt all 15 current cases to DTO leases, repository/persistence
  fakes, and three-case release recording.  Preserve happy path, Hydrangea origin carry, mirror
  adoption, project not found, transcript version reject, idempotent commit, duplicate claim,
  committed-but-unconfirmed, both tombstone recovery cases, stranded activate/discard, path safety,
  and memory carry.  Add v2 opaque payload expectations without deleting any old assertion.
- `PeerTransferChannelTests.swift`: **no behavioral edits**.  It remains the real SyncHost →
  PeerClient reply-routing acceptance pin.  Import-only fallout is acceptable; changing its
  assertions or fake routing is a review stop.
- `TransferGitTests.swift`: keep existing monorepo probe callers and tests; port the four bundle/
  finalize/discard behaviors to `TransferRepositoryTests` with portable git fixtures.
- `GRDBMetadataStoreTests`: pin atomic source tombstone+lock state, atomic destination insert+
  activated state, strict unknown-state decode, bootstrap order, and rollback adapter behavior.
- `AppStoreSyncBridgeTests`: adapt abandoned-lock recovery, bulk handoff, nil delegate capability
  masks, user-facing v2 rejection, and app projection behavior.
- `AppStoreHydrangeaNodeLifecycleTests` + rollout tests: add selector ownership matrix described
  below without weakening existing P1/P2/P3 gates.
- Protocol `WireMessageTests` twins: opaque descriptor/accept/chunk/ack round trips, unknown raw
  kind tolerance, v1-offer decode by v2, and pinned legacy dictionary shape.  Add frozen
  shipped-v1 `ClientMsg` and `HostMsg` decoder models (closed three-case kind enum and original
  field sets) and feed them the actual sorted JSON and CBOR envelopes: the v2 offer must decode and
  reach the fake v1 importer's `.unsupportedFormat` gate; a v1 offer accepted by a v2 importer must
  produce only v1-decodable accept/ack events.  Decode through the envelope and `SyncClient.Event`
  mirror adapters, not just the inner structs.
- ABI fixture tests: regenerate only the 16 files in §1.3 and assert every other fixture unchanged.

### 8.2 New portable `HydrangeaTransferTests`

Port the entire loopback suite and use a real temp git repo.  Add at least these cases:

1. v2↔v2 multiple opaque items round-trip, independently hashed/resumed/placed;
2. one opaque destination skip retains transfer success and fresh-context fallback;
3. duplicate/missing batch decisions fail closed without per-item callbacks;
4. descriptor/chunk hash/count/itemID mismatch rejects;
5. hard v2 source never emits a v1 offer;
6. simulated v1 destination returns `.unsupportedFormat`, source restores, and exact upgrade text
   reaches the result/UI mapper;
7. new destination accepts/recoveries a v1 legacy-native offer;
8. nil payload delegate degrades capabilities/source/inbound cleanly;
9. all three source release cases are observed distinctly and in the correct order;
10. committed-but-unconfirmed retains claim and journal through reconstructed engine;
11. manifest pinned coding and stranded activate/discard are idempotent;
12. credential-like files outside the explicit inventory never enter the offer/staging tree.

### 8.3 Deterministic claim races

`HydrangeaTransferClaimRaceTests` uses continuations/barriers, never sleeps:

- **capture wins, then move:** reader actor-orders first, blocks inside fake capture, writer must not
  publish/detach or enter delegate acquisition until the reader releases; capture completes its
  final git read under the lease;
- **move wins, then capture:** writer actor-orders first, its claim projection is installed before
  the delegate barrier/detach, and a stale captured DTO batch receives no read grant and does no
  git I/O;
- transfer request arrives while data-source batch is suspended before its final revalidation;
- cancellation of queued writer unblocks later readers and leaks no claim;
- **move fails pre-tombstone:** restore finishes while the writer and claimed app projection remain,
  persistence clears next, then authority release returns and publishes the first unclaimed
  revision; the restored controller can never overlap an unclaimed cleanup tail;
- **committed-but-unconfirmed:** retains writer, projection, and `.tombstoned` row after task return
  and after bootstrap; no release callback/event is synthesized;
- **confirmed finalize:** release and unclaimed projection occur only after delegate callback,
  worktree discard, and journal cleanup completion;
- **relaunch:** active inbound/outbound rows bootstrap claims and publish them before either
  durability route starts; a tombstoned row re-drives commit, while offering/staging cleanup
  releases and publishes in the same order as the live path;
- run the same cases through `.replicationProducer` node ownership and compatibility ownership.

Darwin selector additions verify `.replicationProducer` creates exactly one node engine/claim
authority/importer, `.client`/`.server` create exactly one compatibility engine/authority, no route
uses both, generation replacement drains old transfer tasks, and node-owned channel acquisition
does not call the compatibility lease.  Drive the same frozen v1 and v2 offer/chunk/commit/cancel
transcripts through both selectors and compare every emitted `HostMsg` byte-for-byte; additions in
the bridge must be route-conditionals only.  Add the ping-while-remote-transfer-blocked case and a
source scan proving all five `ConnectionHandler` verbs still pass `requireTransferPeer`, with the
remote-source verb also retaining `requireControl(id)` and its surrounding unstructured `Task`.

### 8.4 Baseline accounting and gates

- Standalone package measured here: **611 tests / 69 suites**, pass.  The older planning floor
  588+/67+ is obsolete.  Record the actual delta after adding the four transfer test files; the
  minimum named portable additions are the 15-case loopback port plus DTO, repository, and race
  suites, so any final count with no material increase is a stop.
- `NucleicHydrangeaTests`: reference **144/20**.  Remeasure before edits; node claim/routing/coding
  tests must increase it and all preexisting tests remain.
- Convergence: **207** now; planned manifest **223**, adjusted only for concurrent mapped changes.
- Darwin lifecycle+rollout: reference **24**; add the selector matrix and report the exact delta,
  with three consecutive stable filtered runs.
- `NucleicHydrangeaTests` historical project baseline **144/20** and the user-supplied
  `NucleicHydrangeaTests`/Darwin baselines are acceptance floors, not reasons to edit filters.
- Run protocol ABI checks in both corpora before and after every source move.  Run the portable
  package in a scratch Linux container.  Run Darwin app/Core suites with the macOS toolchain.  The
  known `SessionTokenTallyTests` target break and stale git-signing key are environment hazards;
  isolate the intended filters and disable fixture signing via test environment rather than
  changing product code.

## 9. Green-at-every-stage implementation sequence

Every stage is a separate reviewable commit except CP.1/CP.2, which are one required-member atomic
stage: CP.1 is an uncommitted monorepo-only verification checkpoint and CP.2 completes the package
copy/convergence work before the single CP commit.  There must never be a commit after CP.1.  No
stage commits this scratch file.

### Required-member and conformer ledger

Re-run these searches immediately before each stage, but this HEAD's complete inventory is the
minimum compile matrix.  Adding a required member without updating every entry in its row is a
stage stop; a permissive protocol default is not a substitute.

| Stage | Changed protocol/value surface | Every current or newly required conformer / constructor |
| --- | --- | --- |
| W | open `TransferItemKind` use sites | Both protocol copies and test twins; the only production exhaustive kind switch is monorepo `SessionTransferImporter.fileName(for:)`. `SessionCopy` and coordinator use equality/dictionaries and still compile, but are included in focused build coverage. |
| D | `SessionMetadataStore` atomic transfer methods | `GRDBMetadataStore` is the sole conformance. No test store conforms directly. If a method is added to `WorktreeManaging`, `GitWorktreeManager` is its sole conformance. |
| D | removal of `TransferImportEnvironment` from the engine | `StandardTransferImportEnvironment` and `SessionTransferTests.FakeImportEnvironment` are the only conformers; both cease conforming/being used in this stage. An unused compatibility declaration may be deleted in A, but no engine stores or constructs it after D. |
| D | `HydrangeaTransferPayloadDelegate` | `AppStore` plus the recording fake in `SessionTransferTests` and the DTO coding fixture. Nil is represented only by the optional bundle property later, not by a defaulted fake conformance. |
| D/CP | transfer persistence/repository/transport/mirror/projection ports | `GRDBHydrangeaTransferPersistence` plus the recording persistence fake; the one app `WorktreeManaging` repository adapter, portable GitRunner repository, and recording repository fake; permanent client-runtime transport, compatibility-lease transport, and recording transport; compatibility mirror source and recording mirror source; `AppStore` claim projection on both live routes and a recording projection in portable tests. Every port member is required. |
| CP | `HydrangeaNode.Delegates` gains `transferPayloads` | All **11** constructions: `AppStore+HydrangeaNode` (1), both `HydrangeaNodeHostScopeTests` copies (3 each), and both `HydrangeaNodeTestSupport` copies (2 each). The two public initializers add the same trailing defaulted optional so unrelated adopters remain source-compatible; tests still pass it explicitly where routing is under test. |
| CP | `HydrangeaNodeServerDependencies` gains required transfer runtime/persistence/repository/transport/mirror/claim/projection members | All **7** constructions: `.live` in both `HydrangeaServerLifecycle.swift` copies, the app construction, and two constructions in each `HydrangeaNodeTestSupport` copy. `HydrangeaNodeLifecycleTestSupport` mutates a supplied live value rather than constructing one, but must instrument/drain the new runtime and is in scope. |
| CP | `SyncHostBridge` transfer routing remains signature-compatible | All **10** conformers are compiled: monorepo `AppStore`, `HydrangeaServerBridgeAdapter`, `HydrangeaHostDelegateBridge`, `FakeSyncBridge`, `ImporterBridge`, and `NodeTestCompatibilityBridge`; package twins of the two bridge classes, `FakeSyncBridge`, and `NodeTestCompatibilityBridge`. Existing fail-closed defaults remain only for bridges that advertise neither transfer capability; the server adapter must override all five transfer requirements. |

The package-copy half repeats the D port conformance tests against the Hydrangea modules; it does
not rely on the monorepo test target having compiled a fake with the same name.

### Stage W — protocol v2 and hard-gate UX

Scope:

- both `TransferMessages.swift` protocol copies;
- both `WireMessageTests.swift` and `ProtocolABIFixtureTests.swift` copies;
- the exact 16 fixture files in §1.3;
- `Sources/NucleicCore/Transfer/SessionTransferImporter.swift`, solely to make the open
  `TransferItemKind` conversion compile and to reject every non-legacy `knownItems`/chunk kind
  before `fileName(for:)` or any URL construction until Stage D installs opaque handling;
- `Sources/NucleicCore/Transfer/SessionTransferCoordinator.swift` (source-side normalization of
  `.unsupportedFormat` text only);
- `Tests/NucleicCoreTests/SessionTransferTests.swift` (hard-gate/restore UX and fail-closed
  pre-Stage-D unknown-kind cases only).

Freeze after this stage: all v2 wire type names, field names, coding omissions, limits, and upgrade
text.  The compatibility engine still works and emits format v2 with an empty backend descriptor
array; its legacy-native source path is converted to opaque in Stage D.  Gate: both protocol suites
and corpora, SessionTransferTests filter, a frozen v1 `ClientMsg` decoder/importer test over JSON and
CBOR, a frozen v1 `HostMsg`/`SyncClient.Event` reply decoder test, the full standalone 611/69 floor,
and convergence 207 with only reviewed fixture diffs.

### Stage D — DTO/persistence/repository refactor in the live monorepo

Scope:

- `Sources/NucleicCore/Transfer/`: add DTO, delegate, persistence, repository, and engine files;
  refactor SessionCopy/coordinator/importer/channel/classifier; leave TransferGit logic untouched;
- move `Sources/NucleicCore/Persistence/SessionTransferLock.swift` to
  `Sources/NucleicCore/Transfer/SessionTransferLock.swift`;
- `SessionMetadataStore.swift`, `GRDBMetadataStore.swift`, and their tests for the DTO adapter and
  atomic transition methods;
- `Git/WorktreeManager.swift`, `Transcript.swift`, and `SessionController.swift` only for narrow
  adapter/extraction seams, not general cleanup;
- `AppStore.swift` transfer band and `AppStore+HydrangeaNode.swift` for the concrete delegate and
  adapters, while retaining current hosting;
- SessionTransferTests, TransferGitTests/portable repository source, GRDB tests, and DTO coding
  tests on the monorepo side.

Do **not** add the delegate property to `HydrangeaNode.Delegates`, edit either node-configuration
twin, or touch standalone node test fakes in D.  Before `HydrangeaTransfer` exists, the Hydrangea
twin has no module that can name the delegate type.  Those required-member changes land atomically
in CP after the monorepo-green checkpoint.

Concrete write list (the old lock path is a delete half of the named move):

```text
Sources/NucleicCore/Transfer/HydrangeaTransferDTOs.swift
Sources/NucleicCore/Transfer/HydrangeaTransferEngine.swift
Sources/NucleicCore/Transfer/HydrangeaTransferPayloadDelegate.swift
Sources/NucleicCore/Transfer/HydrangeaTransferPersistence.swift
Sources/NucleicCore/Transfer/SessionCopy.swift
Sources/NucleicCore/Transfer/SessionTransferCoordinator.swift
Sources/NucleicCore/Transfer/SessionTransferImporter.swift
Sources/NucleicCore/Transfer/SessionTransferLock.swift
Sources/NucleicCore/Transfer/TransferChannel.swift
Sources/NucleicCore/Transfer/TransferClassifier.swift
Sources/NucleicCore/Transfer/TransferRepository.swift
Sources/NucleicCore/Persistence/SessionTransferLock.swift
Sources/NucleicCore/Persistence/SessionMetadataStore.swift
Sources/NucleicCore/Persistence/GRDBMetadataStore.swift
Sources/NucleicCore/Git/WorktreeManager.swift
Sources/NucleicCore/Transcript.swift
Sources/NucleicCore/SessionController.swift
Sources/NucleicCore/AppStore.swift
Sources/NucleicCore/AppStore+HydrangeaNode.swift
Tests/NucleicCoreTests/SessionTransferTests.swift
Tests/NucleicCoreTests/TransferGitTests.swift
Tests/NucleicCoreTests/TransferRepositoryTests.swift
Tests/NucleicCoreTests/GRDBMetadataStoreTests.swift
Tests/NucleicCoreTests/HydrangeaTransferDTOCodingTests.swift
```

`Sources/NucleicCore/Transfer/TransferGit.swift` is explicitly read-only in this stage.  If live
symbol search finds another `HydrangeaNode.Delegates(...)` constructor after concurrent changes,
add that exact file to the stage scope before editing it; do not rely on a protocol default to hide
a missed required conformance.

Freeze after this stage: every DTO and delegate/persistence/repository signature in §§2–5.
Gate: existing Darwin transfer/GRDB/bridge tests, unchanged standalone 611/69, and convergence
207/207 green.  No app type remains stored in the five refactored engine files.  Do not create the
package target or expose the delegate through `HydrangeaNode.Delegates` yet.

### Stage CP.1 — claim authority and node-owned live routing (uncommitted checkpoint)

Scope:

- `HydrangeaTransferClaimAuthority.swift` and `HydrangeaTransferEngine.swift` live monorepo files;
- `AppStore.swift` all old set reads/writes, compatibility producer, transfer UI callers, recovery,
  capability fold, and event projection; `AppStore+HydrangeaNode.swift` ownership wiring;
- mapped Node twins: `HydrangeaNode.swift`, configuration, diagnostics, server lifecycle/dependency
  construction, server bridge adapter, durability producer/runtime, client runtime, and
  compatibility lease only where the injected runtime/selector requires it;
- mapped Mesh twins: `SyncHostBridge.swift` and `ConnectionHandler.swift` for owner routing while
  preserving off-loop dispatch;
- every required `HydrangeaNodeServerDependencies` constructor/test twin.  The transfer runtime,
  persistence, repository, transport, mirror, and claim members are deliberately **required** on
  this internal dependency struct; `.live` constructs an explicitly unavailable engine only when
  the public payload delegate is nil.  There is no default that silently creates a second claim
  authority, repeating the 2c/P3 required-member lesson;
- NucleicHydrangea claim/routing tests, AppStore lifecycle+rollout tests, AppStoreSyncBridgeTests,
  lock-reconcile acceptance tests, and SessionTransferTests.

Execution order inside the atomic CP stage is binding.  First edit only the monorepo paths in the
list below and run the complete root monorepo gate, including node-owned source+importer routing,
claim races, selector matrix, GRDB recovery, and the unchanged lock tests.  This proves the live
monorepo refactor before any transfer source is copied.  The Hydrangea twin paths are reserved by
this scope but remain untouched during CP.1; convergence is knowingly transient in the working
tree and **must not be committed or reviewed as a stage result**.  Immediately continue to CP.2,
which creates `HydrangeaTransfer`, updates every twin, restores convergence, runs the standalone
gate, and is the only CP commit point.

Concrete write list:

```text
Sources/NucleicCore/Transfer/HydrangeaTransferClaimAuthority.swift
Sources/NucleicCore/Transfer/HydrangeaTransferEngine.swift
Sources/NucleicCore/AppStore.swift
Sources/NucleicCore/AppStore+HydrangeaNode.swift
Sources/NucleicCore/Node/HydrangeaNode.swift
hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift
Sources/NucleicCore/Node/HydrangeaNodeConfiguration.swift
hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift
Sources/NucleicCore/Node/HydrangeaNodeDiagnostics.swift
hydrangea/Sources/HydrangeaNode/HydrangeaNodeDiagnostics.swift
Sources/NucleicCore/Node/HydrangeaDurabilityDataSource.swift
hydrangea/Sources/HydrangeaNode/HydrangeaDurabilityDataSource.swift
Sources/NucleicCore/Node/Durability/HydrangeaReplicationProducer.swift
hydrangea/Sources/HydrangeaNode/Durability/HydrangeaReplicationProducer.swift
Sources/NucleicCore/Node/Durability/HydrangeaDurabilityRuntime.swift
hydrangea/Sources/HydrangeaNode/Durability/HydrangeaDurabilityRuntime.swift
Sources/NucleicCore/Node/Server/HydrangeaServerLifecycle.swift
hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerLifecycle.swift
Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift
hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift
Sources/NucleicCore/Node/Client/HydrangeaClientRuntime.swift
hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientRuntime.swift
Sources/NucleicCore/Node/Client/HydrangeaClientCompatibilityLease.swift
hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientCompatibilityLease.swift
Sources/NucleicCore/Sync/SyncHostBridge.swift
hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift
Sources/NucleicCore/Sync/ConnectionHandler.swift
hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift
Tests/NucleicCoreTests/HydrangeaTransferClaimRaceTests.swift
Tests/NucleicCoreTests/SessionTransferTests.swift
Tests/NucleicCoreTests/AppStoreSyncBridgeTests.swift
Tests/NucleicCoreTests/AppStoreHydrangeaNodeLifecycleTests.swift
Tests/NucleicCoreTests/HydrangeaNodeLifecycleTestSupport.swift
Tests/NucleicCoreTests/HydrangeaNodeRolloutTests.swift
Tests/NucleicHydrangeaTests/Node/HydrangeaNodeReplicationProducerRaceTests.swift
hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeReplicationProducerRaceTests.swift
Tests/NucleicHydrangeaTests/Node/HydrangeaNodeTestSupport.swift
hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift
Tests/NucleicHydrangeaTests/Node/HydrangeaNodeDTOCodingTests.swift
hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeDTOCodingTests.swift
Tests/NucleicHydrangeaTests/Node/HydrangeaNodeHostScopeTests.swift
hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeHostScopeTests.swift
```

`LockLifecycleLeakTests.swift`, `HydrangeaWireLoopbackTests.swift`, and
`PeerTransferChannelTests.swift` are verification inputs, not write scope.  If an import-only target
move later requires touching one, isolate that import line in Stage CP.2 and leave assertions byte
unchanged.

Freeze at this checkpoint: selector ownership, launch/bootstrap order, off-loop Task placement,
and permanent-vs-compat transport boundaries.  Gate: full monorepo transfer tests, claim races on
both routes, NucleicHydrangea 144/20 baseline plus additions, Darwin selector matrix three times,
and existing lock lifecycle tests unedited and green.  This is the owner-required **monorepo
refactor complete** proof, but not a commit boundary; proceed directly to CP.2.

### Stage CP.2 — create the byte-convergent package target (copy last; same atomic commit)

Scope:

- copy the 12 frozen monorepo transfer files into
  `hydrangea/Sources/HydrangeaTransfer/`, changing import module names only;
- copy the four frozen portable test files into `hydrangea/Tests/HydrangeaTransferTests/`;
- `hydrangea/Package.swift` target/product/test/dependency edges;
- `HydrangeaMesh/PeerClient.swift` import and deletion of
  `HydrangeaMesh/Support/TransferChannel.swift`;
- HydrangeaNode direct target import/dependency sites and exact monorepo twins/import pins;
- `tools/hydrangea-convergence/check.py` changes in §6.2 and its README count/example update.

Concrete write list:

```text
hydrangea/Sources/HydrangeaTransfer/<the 12 TRANSFER_FILES>
hydrangea/Tests/HydrangeaTransferTests/<the 4 TRANSFER_TEST_FILES>
hydrangea/Package.swift
hydrangea/Sources/HydrangeaMesh/PeerClient.swift
hydrangea/Sources/HydrangeaMesh/Support/TransferChannel.swift   (delete)
hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientRuntime.swift
hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientCompatibilityLease.swift
hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift
hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift
hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift
hydrangea/Sources/HydrangeaNode/HydrangeaNodeDiagnostics.swift
hydrangea/Sources/HydrangeaNode/HydrangeaDurabilityDataSource.swift
hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerLifecycle.swift
hydrangea/Sources/HydrangeaNode/Durability/HydrangeaReplicationProducer.swift
hydrangea/Sources/HydrangeaNode/Durability/HydrangeaDurabilityRuntime.swift
hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift
hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift
hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeReplicationProducerRaceTests.swift
hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift
hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeDTOCodingTests.swift
hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeHostScopeTests.swift
Sources/NucleicCore/Sync/PeerClient.swift                       (import-collapse pin counterpart)
Sources/NucleicCore/Node/Client/HydrangeaClientRuntime.swift    (pin counterpart)
Sources/NucleicCore/Node/Client/HydrangeaClientCompatibilityLease.swift
Sources/NucleicCore/Node/Server/HydrangeaServerBridgeAdapter.swift
Sources/NucleicCore/Node/HydrangeaNode.swift
Sources/NucleicCore/Node/HydrangeaNodeConfiguration.swift
Sources/NucleicCore/Node/HydrangeaNodeDiagnostics.swift
Sources/NucleicCore/Node/Server/HydrangeaServerLifecycle.swift
Sources/NucleicCore/Node/Durability/HydrangeaReplicationProducer.swift
tools/hydrangea-convergence/check.py
tools/hydrangea-convergence/README.md
```

The copied monorepo files/tests themselves are frozen inputs in this stage; only their new
Hydrangea counterparts are created.  If exact import-collapse pins require a monorepo import-block
counterpart edit, it must be limited to that block and documented in `PINNED_FILE_DIFFERENCES`.

The convergence mapping and copies land in the same CP commit as CP.1, so the gate is green from
the first revision in which the target exists and there is no committed revision with divergent
node twins.  Gate: standalone package ≥611/69 plus additions,
NucleicHydrangea, convergence planned 223/223, root protocol ABI corpus, and a source scan proving
no `Session|Project|WorktreeManaging|SessionMetadataStore` import/storage leaks into the target.

### Stage A — app/UI cleanup and compatibility-retirement readiness

Scope:

- remaining `AppStore.swift` transfer methods become thin calls/event folds; delete any retained,
  already-unused `StandardTransferImportEnvironment` declaration and direct importer/coordinator
  factories;
- UI tests for progress, upgrade text, stranded activate/discard, and bulk results;
- no deletion yet of the selector or compatibility lease, but add a demolition-list test/grep
  proving the permanent node engine has no reference to `openTransferChannelIfCapable`.

Concrete write list at this HEAD is:

```text
Sources/NucleicCore/AppStore.swift
Sources/NucleicCore/AppStore+HydrangeaNode.swift
Sources/NucleicApp/RemoteAccessView.swift
Sources/NucleicApp/RootView.swift
Tests/NucleicCoreTests/AppStoreSyncBridgeTests.swift
Tests/NucleicCoreTests/AppStoreTests.swift
```

Re-run the transfer-symbol search before the stage only to detect concurrent additions; widen the
reviewed scope explicitly if one appears, never by treating a directory search as write authority.

Gate: Darwin transfer/bridge/UI filters and selector matrix.  This stage may be folded into atomic
Stage CP if splitting would leave duplicate run loops; it may not precede CP.1.

### Stage Docs — coordinated documentation only

Scope is exactly:

```text
hydrangea/docs/HYDRANGEA_SDK_DESIGN.md
docs/MESH_TRANSFER.md
hydrangea/docs/MESH_TRANSFER.md
docs/HYDRANGEA_SHARDING.md
hydrangea/docs/HYDRANGEA_SHARDING.md
docs/LOCKING.md                         (anchors/symbols only if changed)
hydrangea/docs/LOCKING.md               (same conditional edit, byte-convergent)
```

Run all relevant doc-copy byte comparisons after edits.

## 10. Documentation amendments for the docs stage

1. `hydrangea/docs/HYDRANGEA_SDK_DESIGN.md` §5.4:
   - re-anchor the read side from stale `AppStore.swift:16064` to
     `hydrangeaCapturableSessionInputs` around 17030–17104, explicitly naming all three checks;
   - add the write/source lease span 18670–18828;
   - add a Status paragraph recording both 2026-08-15 owner decisions: refactor-monorepo-first then
     byte-convergent copy, and hard v2/no downgrade/no capability with the source upgrade UX;
   - record the tolerant `TransferItemKind` decision and why backend descriptors cannot appear in
     `knownItems` before the format gate;
   - absorb the §3.4 obligation that `SessionTransferLock` becomes stable Codable with fixtures;
   - record selector-based claim ownership and optional delegate degradation;
   - amend §6 to state that the Phase-4 durable port remains transactionally co-located in GRDB
     through rollback, and define the later import/dual-write prerequisite before it moves into
     node storage.
2. `docs/MESH_TRANSFER.md` and `hydrangea/docs/MESH_TRANSFER.md`:
   - replace the package-only provenance header with one neutral identical keep-in-sync header so
     the two files can be truly byte-identical, then require `cmp`;
   - add a prominent supersession note: the documented AppStore-owned engine/importer/recovery
     architecture is the historical mesh implementation and ownership moves to HydrangeaNode in
     SDK Phase 4; protocol/2PC invariants remain normative;
   - fix the mesh `Phase 5` heading to DONE to match its body;
   - explicitly disambiguate mesh Phase 4 (pairing/presence), mesh Phase 5 (transfer), and SDK
     Phase 4 (transfer-engine migration);
   - retain the live two-Mac validation item as open/residual, not silently mark it done;
   - update ownership/type links after the target copy, keeping the two files byte-identical.
3. `docs/HYDRANGEA_SHARDING.md` and `hydrangea/docs/HYDRANGEA_SHARDING.md`:
   - replace stale `transferringSessions (AppStore.swift:1181)` with the current 1953 anchor for
     historical text and then name the Phase-4 claim authority as its replacement;
   - change the stale “actor owned by AppStore” producer ownership prose to node ownership while
     preserving same-actor structural git serialization; keep both documents byte-identical.
4. No semantics change is needed in `LOCKING.md` §4.4.3/§9.2: “commits, never merges upward” and
   “mid-transfer = Held” remain normative.  Update only symbols/anchors if implementation names
   change, in both copies together.

## 11. Risks and explicit refutation targets

1. **Synchronous-acquisition proof (highest risk).** Refute any design that detaches, then awaits a
   node claim.  Acceptance requires the writer/read-lease ordering tests, source shape inspection,
   and evidence the writer is active before the delegate actor hop.  Also refute capture leases
   released by unstructured Tasks.
2. **Three-state collapse.** Search for Boolean release/success and two-case enums.  Force a
   post-tombstone channel loss, reconstruct the engine, and prove the session is inert, the lock
   and writer remain tombstoned, and later recovery finalizes without restore.
3. **Off-loop dispatch regression.** Barrier-block a remotely requested move and prove pings/reads
   continue.  Review `ConnectionHandler` rather than accepting an engine unit test alone.
4. **Unreviewed fixture drift.** Only the four representative frame pairs per corpus may change.
   Diff every other corpus file byte-for-byte and prove legacy kind/resume encodings separately.
5. **Old-destination UX.** Use an actual v1 decoder/importer fake, not a hand-thrown new error;
   prove it decodes the additive offer, returns unsupported format, source restores, and source
   overrides its generic message with the update instruction.
6. **Opaque-item ambiguity/path injection.** Multiple items of one kind must resume and ack by
   itemID; duplicate/unsafe IDs, descriptor/chunk disagreement, oversized metadata, and missing
   batch decisions all fail closed.
7. **Storage split crash window.** Phase 4 must not introduce a second journal owner.  Review GRDB
   transactions for tombstone+state and activation+state.  Any proposal to move the row early must
   first provide a crash proof stronger than the retained single transaction.
8. **Live two-Mac validation gap.** The transfer engine has never been validated end-to-end on two
   physical Macs.  The ported real-git loopback suite, unchanged real PeerClient reply-routing
   test, protocol round trips, and byte-frozen fixtures substantially mitigate logic/transport/ABI
   risk, but do not test real dual-device lifecycle, sandbox homes, or network churn.  Keep a
   physical two-Mac canary as a release follow-up and report the residual if unavailable.
9. **Compatibility-lease demolition dependency.** The permanent node engine must use committed
   client runtime transport directly.  A grep/reference test rejects any dependency from it to
   `openTransferChannelIfCapable`.  Only the compatibility adapter may reference that helper, so
   selector retirement is a deletion, not another transfer rewrite.
10. **Nil delegate and required-member traps.** Exercise full Mac, observation-only/phone, and
    daemon construction.  Optional public delegate means graceful unavailable; required internal
    persistence/repository/claim dependencies mean omitted coherence wiring is a compile error,
    following the 2c/P3 lesson.
11. **Lock release regression.** Run existing lock lifecycle/refusal tests without editing their
    assertions.  Detach must not look “gone,” and clearing the source claim must not precede
    destination confirmation/finalize.
12. **Credential exfiltration.** The opaque facility is powerful enough to carry arbitrary bytes.
    The app conformance must use an explicit backend artifact allowlist with no credential-store
    handles, and a negative test must seed plausible auth files and prove they never appear in the
    inventory, offer, staging directory, or metadata.

## 12. Final verifier checklist

- [ ] Hard v2, no downgrade, no new capability.
- [ ] Old destination reaches `.unsupportedFormat` and user sees the destination-update fix.
- [ ] Opaque offer descriptors are additive and outside legacy `knownItems`.
- [ ] A v1 offer fixes a legacy-only accept/chunk-ack dialect; no reply decoder sees
      `.backendPayload` without a recorded v2 offer.
- [ ] Legacy kind strings, flat resume array, frozen covalence key, and seven unchanged frames have
      zero drift.
- [ ] Delegate is DTO-only, optional, batch-shaped, and covers all eight responsibilities.
- [ ] Source release has restore/finalize/committedButUnconfirmed as distinct cases.
- [ ] Mirror fast path is internal, not a delegate method.
- [ ] Engine stores no Session/Project/Worktree/metadata-store/worktree-manager app type.
- [ ] Claim is a writer/read-lease authority, wins before detach, covers both routes and both
      durability entry points, and bootstraps from active locks.
- [ ] All old set reads and lock guards use the required synchronous projection; acquire publishes
      before detach, release publishes after writer release, and committed-but-unconfirmed retains it.
- [ ] Source tombstone+lock and destination insert+lock remain atomic GRDB transactions.
- [ ] Node route owns importer/source loop; compatibility route is byte-equivalent; remote request
      remains off-loop.
- [ ] Permanent engine has no compatibility-lease dependency.
- [ ] HydrangeaNodeTests directly depends on/imports HydrangeaTransfer after the mesh shim deletion.
- [ ] HydrangeaTransfer target/product/tests/dependencies land only after monorepo refactor green.
- [ ] Convergence target and copies land together; planned 223 mappings, zero drift; TransferGit
      exclusion retained and TransferChannel shim exclusion removed.
- [ ] Portable, protocol, NucleicHydrangea, GRDB, Darwin selector, ABI, convergence, and unchanged
      PeerTransferChannel/lock acceptance pins all pass.
- [ ] Doc anchors/status/supersession/phase collision/Phase-5 heading/sharding anchor are updated in
      coordinated copies.
- [ ] Physical two-Mac validation is either recorded or explicitly remains residual risk.

## Implementation notes (Stage W)

- Implemented the byte-convergent protocol-v2 wire in both `TransferMessages.swift` copies.
  `TransferItemKind` is now the tolerant single-value raw-string struct; the three legacy values
  retain scalar JSON/CBOR bytes, and `.backendPayload` is the fourth known value.
- `TransferOffer.backendPayloadItems` carries the versioned opaque descriptor outside
  `knownItems`; `TransferAccept` carries item-ID resume/skip arrays; chunks and acknowledgements
  carry an optional `itemID`. Empty additive arrays and nil IDs are omitted, so legacy built-in
  frames retain their old shapes. `backendPayloadResume` is canonicalized by `itemID`.
- The compatibility importer remains legacy-only until the engine refactor. After its format gate
  it rejects nonempty opaque descriptor lists and non-transcript/native `knownItems` before path
  construction; it also rejects item-ID/backend/future chunks before path construction. Stage R
  must replace these temporary fail-closed guards with descriptor validation and opaque staging.
- Frozen-v1 models decode the real v2 offer envelope in JSON and CBOR, including its closed
  three-case kind enum, before a fake v1 importer returns `unsupportedFormat`. Separate frozen-v1
  host/event models decode legacy-only accept and ack replies. Wire tests also pin legacy kind
  scalar bytes, the flat `resumeFrom:["transcript",1]` shape, empty-field omission, and future-kind
  tolerance.
- Regenerated both ABI corpora with `NUCLEIC_UPDATE_PROTOCOL_ABI=1`. Hash comparison against the
  pre-edit corpus found exactly the 16 enumerated files changed: JSON/CBOR pairs for
  `transferOffer`, `transferChunk`, `transferAccept`, and `transferChunkAck` in each corpus. Every
  other fixture, including the seven transfer/welcome obligations, stayed byte-identical. The
  offer fixture now pins both `covalenceOriginDeviceID` and `carbonOriginDeviceID`.
- Scratch-container verification: standalone `swift build && swift test` passed 615 tests / 69
  suites (611 + 4); root `swift test --filter NucleicProtocolTests` passed 352 tests / 36 suites;
  convergence passed 207/207 with zero drift. The existing Core `SessionTransferTests` target is
  unavailable on Linux and matched no tests, but the full root build compiled the importer.
- Deviation handed to Stage R: source-side normalization of an old destination's
  `.unsupportedFormat` message was not edited because `SessionTransferCoordinator.swift` and its
  Core tests were outside this task's binding write scope. Stage R must map that reason to exactly
  `TransferRejectReason.unsupportedFormatSourceMessage` before surfacing it. Stage R must also
  enforce the descriptor limits and preserve a recorded v1 offer's legacy-only reply dialect.

## Implementation notes (Stage R) — CHECKPOINT: AppStore edits blocked

- Dependency validation: Stage W commit `bcdc27b13878434e0916a3dad7f7b6b3674e4979` was the exact
  starting HEAD. Its v2 types, additive omission behavior, compatibility gate, and 16-file fixture
  report matched the source and fixtures relied on here.
- Completed but uncommitted: DTO source/destination lease families and the exact optional
  `HydrangeaTransferPayloadDelegate`; DTO persistence/repository ports and live adapters;
  DTO-only `SessionHydrangeaCopy`, coordinator, importer, and classifier; internal mirror source;
  three-state release; opaque descriptor validation/staging; one-shot batch destination resolution;
  v1-only accept/ack behavior (including a legacy `alreadyHaveItems` skip for native payloads);
  nil-delegate transfer-unavailable behavior; source-owned unsupported-format normalization;
  `SessionController.transferPayloadInventory()` with a Claude-native-only allowlist; stable
  `SessionTransferLock` coding keys; and a 23-case DTO loopback suite plus the unchanged-behavior
  peer reply-routing adaptation.
- The scratch Linux build compiled every changed transfer source and stopped only at the untouched
  stale `AppStore.swift` call sites. Convergence passed 207/207 with zero drift before the final
  unmapped-only follow-up edits; `git diff --check` was clean. Darwin tests were not started because
  the target cannot compile until the AppStore integration lands.
- Blocker: every authorized `apply_patch` probe against `AppStore.swift`, including the one-line
  protocol-conformance edit, was refused because Nucleic's lock service was unreachable. Probes
  were spaced 2–3 minutes through the full supervisor-directed 30-minute window. No bypass was
  attempted and no commit was made.
- Pending `AppStore.swift` edits, in required implementation order:
  1. Add `HydrangeaTransferPayloadDelegate` conformance and the in-memory source-lease context map.
  2. Replace `StandardTransferImportEnvironment` in the importer factory with DTO persistence/
     repository adapters, this payload delegate, and the internal mirror-source closure.
  3. Convert interrupted-arrival prompts/discard and outbound tombstone recovery to manifest and
     `TransferDiscardWorktreeRequest` DTOs.
  4. Add destination project resolution, single-batch Claude payload placement, DTO activation,
     and DTO discard delegate methods; retain the exact host/sandbox Claude layout rule.
  5. Add source lease acquisition/release: synchronously detach before the first await, preserve
     the owner-required `try?` finalize-without-merge behavior, enumerate payloads through
     `SessionController`, and keep restore/finalize/committed-but-unconfirmed distinct.
  6. Reduce `moveSession` to channel/capability preflight plus the coordinator engine call, with
     channel close and existing diagnostics/error behavior.
  7. Move `transferableSessions` to `TransferSourceEligibilityFacts` and add the `.unavailable`
     user-facing error mapping.
  8. Rebuild, fix any integration-only type errors, then run the requested Linux, convergence, and
     isolated Darwin filter matrix before committing.
- Scope-forced deviations to review when resuming: the existing `SessionMetadataStore` API has no
  DTO tombstone entry point, so the temporary adapter retains the pre-existing two-call source
  tombstone/state sequence; adapter structs still name `SessionMetadataStore`/`WorktreeManaging`,
  while the coordinator/importer/copy themselves store only DTO ports. Moving those adapters into
  GRDB/WorktreeManager was outside this Stage R binding scope. The owner explicitly required
  preserving `try?` source finalization, overriding the blueprint paragraph that rejected on a
  finalization error.

## Verification notes

- Adversarial verification dependency gate failed on 2026-08-15. `HEAD` is
  `bcdc27b13878434e0916a3dad7f7b6b3674e4979`, and an all-ref Phase 4 history search finds only
  Stage W. The reported Stages R, C, and P are not committed.
- The Stage R checkpoint remains an uncommitted partial refactor in the nine paths listed by
  `git diff --name-status`; the required transfer engine, DTO, payload-delegate, persistence,
  repository, claim-authority, moved-lock, and standalone-package paths are absent. The existing
  `AppStore.swift` still contains the pre-refactor request/move implementation, and no
  `HydrangeaTransfer` product, target, or test target is declared.
- Verdict: **DO-NOT-SHIP (structural prerequisite failure)**. The invariant-preservation map cannot
  be walked beyond Stage W, and the claim-race, three-state-release, 2PC, facade, convergence, and
  requested baseline claims are untestable because their enforcement sites/targets do not exist.
  Per the verifier instruction to stop on structural failure, no source fix, baseline run, commit,
  or macOS VM allocation was attempted.
