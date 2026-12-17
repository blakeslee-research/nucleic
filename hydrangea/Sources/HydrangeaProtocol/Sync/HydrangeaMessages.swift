import Foundation

/// Hydrangea's shard replication vocabulary — how one body of data stays whole across machines
/// (docs/HYDRANGEA_SHARDING.md §8.1). Value types (stream keys, heads) plus the fetch/reply
/// payloads behind the envelope verbs. Every client verb is sent only to peers advertising
/// `WireCapabilities.canServeHydrangea` (an older peer throws on the unknown `ClientMsg` tag);
/// the host pushes ride the `.unknown` fallback but still need `SyncClient.Event` cases or a
/// requester silently drops them.
///
/// Like transcript sync, Hydrangea has its own format version, independent of the negotiated
/// `SyncProtocol` wire dialect.
public enum HydrangeaFormat {
    public static let version = 1
    /// §8.3 flow control: a server keeps at most this many un-acked `hydrangeaShardData` frames
    /// in flight per request, then waits for `hydrangeaShardAck` (the transfer window, NOT the
    /// transcript fire-and-stream).
    public static let shardAckWindow = 4
}

/// Classification marker for an explicit refusal which is safe to retry only against the same
/// host and request ID. The payload stays a legacy error string; this adds no wire field or ABI.
public enum HydrangeaDispatchRefusalClass {
    public static let transientPrefix = "TRANSIENT: "

    public static func isTransient(_ error: String?) -> Bool {
        error?.hasPrefix(transientPrefix) == true
    }
}

/// The stream kinds a project's Hydrangea data is decomposed into (spec §3). Raw values are the
/// frozen wire/manifest strings — never rename.
public enum HydrangeaStreamKind: String, Sendable, Codable, CaseIterable {
    /// A live session worktree's uncommitted state: two trees (working files + index),
    /// shipped as thin incremental packs (spec §3.1).
    case worktreeSnapshot
    /// Git objects the origin doesn't have: per-session branch deltas, plus the per-project
    /// base chain (`sessionID == nil`) — the whole graph for `localOnly` projects, and the
    /// local-ahead-of-origin base/trunk deltas for cloned ones (spec §3.2).
    case history
    /// The agent CLI's own append-only resume file, shipped as byte-range segments (spec §3.3).
    case nativeTranscript
    /// The per-domain lock ledger (spec §3.4, §17) — carries lock events, not project content.
    /// Defined from day one so the manifest schema is frozen; produced only from phase 7.
    case lock
    /// A session's recorded trace (C3, `HydrangeaTraceEvent` segments), kept in its own store root
    /// (`hydrangea-trace/`). Heads and `heads.json` decode all-or-nothing, so a `trace` head must
    /// never reach a peer that did not advertise `WireClientCapabilities.canServeHydrangeaTrace`:
    /// one leaked head fails that peer's whole heads exchange for the project.
    case trace
}

/// What a manifest's shard payload concatenates to (spec §6.3).
public enum HydrangeaPayloadKind: String, Sendable, Codable {
    case gitPack
    case jsonlSegment
    case lockEvent
    /// A `trace` segment: a `HydrangeaTraceSegmentHeader` line, then one event per line.
    case traceSegment
}

/// Identifies one manifest chain: a project's stream, optionally scoped to a session
/// (spec §2, §8.1). `sessionID == nil` is the per-project chain of that stream (the base
/// `history` chain; a lock ledger keys its domain ref via the manifest's `branch` field).
public struct HydrangeaStreamKey: Sendable, Codable, Hashable {
    public let projectUUID: UUID
    public let stream: HydrangeaStreamKind
    public let sessionID: String?

    public init(projectUUID: UUID, stream: HydrangeaStreamKind, sessionID: String? = nil) {
        self.projectUUID = projectUUID
        self.stream = stream
        self.sessionID = sessionID
    }
}

/// The newest manifest of a stream a member holds — gossiped as *state*, not an event, so a
/// missed push is irrelevant (spec §2, §8.2). Advancing a head is fenced by the §10 rule
/// (`HydrangeaShardStore.advanceHead`): `(generation, seq)` may only increase.
public struct HydrangeaHead: Sendable, Codable, Hashable {
    public let key: HydrangeaStreamKey
    public let manifestID: String
    public let ownerGeneration: UInt64
    public let snapshotSeq: UInt64
    /// The holder stores this chain's blobs but lacks the project key (spec §4.3) — it can
    /// mirror, not restore; the owner surfaces it. Decode-defaults to `false`.
    public let keyMissing: Bool
    /// What this member deliberately keeps reachable for restore beyond the live `parentManifest`
    /// chain (see `HydrangeaHeadRetention`). Gossiped with the head because the members deciding
    /// what they may delete need the holder's own answer, not a guess derived from the chain.
    ///
    /// `nil` is **legacy or unknown** — a head from a build that predates the field, or one whose
    /// producer has nothing to say — and must never be read as "this member retains nothing". The
    /// explicit known-empty assertion is `HydrangeaHeadRetention(retainedRestoreRoots: [])`; the
    /// difference matters because the empty reading licenses deletion and the unknown one does not.
    ///
    /// Absent on the wire decodes to `nil`, and a `nil` retention encodes to *no key at all* (the
    /// synthesized encoder omits it), so a head produced today is byte-identical to the heads
    /// already pinned in the ABI corpus.
    public let retention: HydrangeaHeadRetention?
    /// Stable producer lane for project-scoped content. Absent on legacy and single-authority
    /// heads; omitted from both JSON and CBOR when nil.
    public let ownerDeviceID: String?
    /// Project-key generation needed to open this head. Absent means generation 1.
    public let keyGeneration: UInt64?

    public init(
        key: HydrangeaStreamKey, manifestID: String, ownerGeneration: UInt64,
        snapshotSeq: UInt64, keyMissing: Bool = false,
        retention: HydrangeaHeadRetention? = nil,
        ownerDeviceID: String? = nil, keyGeneration: UInt64? = nil
    ) {
        self.key = key
        self.manifestID = manifestID
        self.ownerGeneration = ownerGeneration
        self.snapshotSeq = snapshotSeq
        self.keyMissing = keyMissing
        self.retention = retention
        self.ownerDeviceID = ownerDeviceID
        self.keyGeneration = keyGeneration
    }

    private enum CodingKeys: String, CodingKey {
        case key, manifestID, ownerGeneration, snapshotSeq, keyMissing, retention
        case ownerDeviceID, keyGeneration
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(HydrangeaStreamKey.self, forKey: .key)
        manifestID = try c.decode(String.self, forKey: .manifestID)
        ownerGeneration = try c.decode(UInt64.self, forKey: .ownerGeneration)
        snapshotSeq = try c.decode(UInt64.self, forKey: .snapshotSeq)
        keyMissing = try c.decodeIfPresent(Bool.self, forKey: .keyMissing) ?? false
        retention = try c.decodeIfPresent(HydrangeaHeadRetention.self, forKey: .retention)
        ownerDeviceID = try c.decodeIfPresent(String.self, forKey: .ownerDeviceID)
        keyGeneration = try c.decodeIfPresent(UInt64.self, forKey: .keyGeneration)
    }
}

/// One exact lane head, named by every coordinate that identifies it: a materialization consumer
/// resolves this and nothing looser, so a different writer's or generation's head can never be
/// substituted for it.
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

/// One branch a pin promises, by full ref and the exact tip the pinned history reaches.
public struct HydrangeaPinnedBranch: Sendable, Codable, Equatable {
    /// Full `refs/heads/...` name.
    public let ref: String
    public let tipSHA: String

    public init(ref: String, tipSHA: String) {
        self.ref = ref
        self.tipSHA = tipSHA
    }
}

/// Everything a receiver needs to reproduce one source device's project exactly: the two lane
/// heads it must walk, the branches those heads promise, and the checkout state to land on.
///
/// Pure vocabulary: it asserts nothing about the values it carries. Whether the named heads are
/// held, and whether the promised branches are actually reachable, is checked where it can be.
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

/// How a destination host came to hold the project a session starts in. `held` means it already
/// had it; `materialized` means it reproduced it from pinned Hydrangea content; `cloned` means it
/// fell back to Git.
public enum HydrangeaProjectAcquisition: String, Sendable, Codable, Equatable {
    case held
    case materialized
    case cloned
}

/// Evidence that a host can actually read one project key generation — the result of a successful
/// custody read, never an inference from pairing, an offered credential, or a non-missing head.
public struct HydrangeaDecryptableProjectKey: Sendable, Codable, Equatable, Hashable {
    public let projectUUID: UUID
    public let generation: UInt64

    public init(projectUUID: UUID, generation: UInt64) {
        self.projectUUID = projectUUID
        self.generation = generation
    }

    private enum CodingKeys: String, CodingKey { case projectUUID, generation }
}

/// A destination's proof that it applied one exact writer-lane pair: both pinned heads must name
/// this writer and source UUID for the proof to be valid.
public struct HydrangeaAppliedProjectPin: Sendable, Codable, Equatable {
    /// Destination-local project ID whose common Git object database was verified.
    public let projectID: ProjectID
    public let sourceProjectUUID: UUID
    public let writerDeviceID: String
    public let historyManifestID: String
    public let rootCheckoutManifestID: String

    public init(
        projectID: ProjectID, sourceProjectUUID: UUID, writerDeviceID: String,
        historyManifestID: String, rootCheckoutManifestID: String
    ) {
        self.projectID = projectID
        self.sourceProjectUUID = sourceProjectUUID
        self.writerDeviceID = writerDeviceID
        self.historyManifestID = historyManifestID
        self.rootCheckoutManifestID = rootCheckoutManifestID
    }

    private enum CodingKeys: String, CodingKey {
        case projectID, sourceProjectUUID, writerDeviceID
        case historyManifestID, rootCheckoutManifestID
    }
}

/// One manifest a member keeps reachable for restore after garbage collection severed its segment
/// from the current `parentManifest` chain (spec §10). Carries the root itself — `manifestID` plus
/// the `(ownerGeneration, snapshotSeq)` that place it in the chain's history — and the parentless
/// checkpoint that cut the segment loose, because a reader needs both to tell "still reachable the
/// ordinary way" from "reachable only because it is pinned here".
///
/// Pure vocabulary: it asserts nothing about the values it carries. Whether a root names a manifest
/// this member actually holds, and whether its successor checkpoint really is parentless, is
/// checked in the store layer (`HydrangeaShardStore`), which is the only place that can look.
public struct HydrangeaRetainedRestoreRoot: Sendable, Codable, Hashable {
    public let manifestID: String
    public let ownerGeneration: UInt64
    public let snapshotSeq: UInt64
    /// The parentless checkpoint which severed this root's segment from the current
    /// `parentManifest` chain.
    public let successorCheckpointManifestID: String

    public init(
        manifestID: String, ownerGeneration: UInt64, snapshotSeq: UInt64,
        successorCheckpointManifestID: String
    ) {
        self.manifestID = manifestID
        self.ownerGeneration = ownerGeneration
        self.snapshotSeq = snapshotSeq
        self.successorCheckpointManifestID = successorCheckpointManifestID
    }
}

/// A member's assertion of what it retains for restore, gossiped inside `HydrangeaHead.retention`.
/// Versioned on its own `v` — independent of both `HydrangeaFormat.version` and the negotiated wire
/// dialect — so the retention vocabulary can grow without disturbing the head's frozen shape. A
/// reader that does not recognise `v` treats the whole assertion as *unknown*, exactly as it treats
/// an absent one, and never as empty.
///
/// An empty `retainedRestoreRoots` is meaningful and is the common case: it says "I have looked,
/// and nothing outside the live chain is pinned here" — which is precisely what a `nil` retention
/// cannot say.
public struct HydrangeaHeadRetention: Sendable, Codable, Hashable {
    /// The retention vocabulary version this value speaks.
    public static let version = 1

    /// Exactly `HydrangeaHeadRetention.version` (1) today.
    public let v: Int
    /// The pinned roots, in the deterministic order producers emit them: ascending by
    /// `(ownerGeneration, snapshotSeq, manifestID)`. Sorting is the producer's job — two members
    /// retaining the same set then gossip the same bytes, so a difference between two heads is a
    /// real difference and not an ordering artifact.
    public let retainedRestoreRoots: [HydrangeaRetainedRestoreRoot]
    /// How many roots the full assertion holds when `retainedRestoreRoots` is only its newest
    /// tail (owner decision 2026-10-31: the roots left the head for the
    /// `org.hydrangea.retention.roots` live view, and every root is still kept). Nil means the list
    /// above is the whole assertion, which is every head on disk and every head a host sends with
    /// at most `HydrangeaRetentionRootsChannel.headTailCount` roots.
    ///
    /// A host states it only to a client that advertised `canPageHydrangeaRetentionRoots`, and a
    /// host that states it also serves the view: there is no separate host capability bit, because
    /// only a build that serves the view ever bounds a head this way. Omitted on the wire when
    /// nil, so every head pinned in the ABI corpus is byte-identical.
    public let retainedRestoreRootCount: Int?
    /// The canonical digest of the full ordered assertion (`HydrangeaRetentionRoots.digest`),
    /// beside `retainedRestoreRootCount`. A receiver validates an assembled list against it before
    /// the head is used, and two members compare custody claims by it without paging. Omitted on
    /// the wire when nil.
    public let retainedRestoreRootsDigest: String?

    public init(
        v: Int = HydrangeaHeadRetention.version,
        retainedRestoreRoots: [HydrangeaRetainedRestoreRoot],
        retainedRestoreRootCount: Int? = nil,
        retainedRestoreRootsDigest: String? = nil
    ) {
        self.v = v
        self.retainedRestoreRoots = retainedRestoreRoots
        self.retainedRestoreRootCount = retainedRestoreRootCount
        self.retainedRestoreRootsDigest = retainedRestoreRootsDigest
    }
}

// MARK: - Retention roots channel (org.hydrangea.retention.roots)

/// The live view that serves a head's full retained-root list in pages, the precedent being the
/// workspace-lease channel (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §2.2): it rides
/// `viewOpen`/`viewFrames` under an SDK namespace, so no `ClientMsg`/`HostMsg` kind is added and
/// `protocol-abi` is untouched. Its own payloads are pinned in `fixtures/retention-roots/v1`.
///
/// One view answers one head. The first frame is a `replace` whose body is a
/// `HydrangeaRetentionRootsHeader`; each later `append` carries a `HydrangeaRetentionRootsPage` body
/// and the page's roots as a JSON array in the frame's `blob`. The host completes the view after
/// the last page. A resync starts over with a fresh `replace`, so a client resets on every one.
public enum HydrangeaRetentionRootsChannel {
    public static let namespace = "org.hydrangea.retention.roots"
    public static let currentVersion = 1
    /// The newest roots every head keeps in `retainedRestoreRoots`. No reader decides anything
    /// from more than the newest roots of a head: the producer appends one root per checkpoint,
    /// so a receiver whose last full list is up to this many checkpoints old completes the new one
    /// locally, and a peer that cannot page still holds its newest restore points. 64 roots of
    /// about 215 bytes keep a head near 14 KB.
    public static let headTailCount = 64
}

/// The `viewOpen.params`: which head's roots, and what the client already holds.
public struct HydrangeaRetentionRootsParams: Sendable, Codable, Equatable {
    public let channelVersion: Int
    public let key: HydrangeaStreamKey
    /// The writer lane, for a writer-discriminated stream. Absent for a client that reads only
    /// legacy heads, which name no writer.
    public let writerDeviceID: String?
    /// The head the roots belong to. A host whose current head differs closes the view
    /// `notFound`; the client asks again for the head it next sees.
    public let manifestID: String
    /// The client already holds the first `haveCount` roots of the full list, whose digest is
    /// `haveDigest`. A host that agrees sends from `haveCount`; otherwise from the start.
    public let haveCount: Int?
    public let haveDigest: String?

    public init(
        channelVersion: Int = HydrangeaRetentionRootsChannel.currentVersion,
        key: HydrangeaStreamKey, writerDeviceID: String?, manifestID: String,
        haveCount: Int? = nil, haveDigest: String? = nil
    ) {
        self.channelVersion = channelVersion
        self.key = key
        self.writerDeviceID = writerDeviceID
        self.manifestID = manifestID
        self.haveCount = haveCount
        self.haveDigest = haveDigest
    }
}

/// The `replace` frame body that starts (or restarts) a view: the full list's size and digest,
/// and the half-open range `[start, end)` of roots the pages carry. `end` stops short of the
/// tail the head already carries.
public struct HydrangeaRetentionRootsHeader: Sendable, Codable, Equatable {
    public let count: Int
    public let digest: String
    public let start: Int
    public let end: Int

    public init(count: Int, digest: String, start: Int, end: Int) {
        self.count = count
        self.digest = digest
        self.start = start
        self.end = end
    }
}

/// An `append` frame body: where the page's roots (in the frame's `blob`) start in the full list.
public struct HydrangeaRetentionRootsPage: Sendable, Codable, Equatable {
    public let offset: Int

    public init(offset: Int) {
        self.offset = offset
    }
}

// MARK: - Fetch/reply payloads (§8.1)

/// Requester→holder: "send me your Hydrangea heads" (`nil` project = all enrolled). Heads are
/// *state*, not events — the reply is one idempotent `hydrangeaHeads` snapshot, and a missed
/// `hydrangeaHeadAdvanced` push is irrelevant once these are exchanged (§8.2 step 4).
public struct HydrangeaHeadsFetch: Sendable, Codable, Equatable {
    public let requestID: String
    public let projectUUID: UUID?
    public let formatVersion: Int
    /// For a requester that advertised `WireClientCapabilities.canDigestHydrangeaHeads`: the
    /// canonical digest (`HydrangeaHeadsDigest`) of the heads it last received from this holder,
    /// per project. A holder whose own projected heads for a project hash the same lists it in
    /// `HydrangeaHeadsReply.unchangedProjects` instead of sending them. Nil (the default) is
    /// omitted from the wire, so a fetch without digests is byte-identical to today's.
    public let projectDigests: [HydrangeaProjectHeadsDigest]?

    public init(
        requestID: String, projectUUID: UUID?, formatVersion: Int = HydrangeaFormat.version,
        projectDigests: [HydrangeaProjectHeadsDigest]? = nil
    ) {
        self.requestID = requestID
        self.projectUUID = projectUUID
        self.formatVersion = formatVersion
        self.projectDigests = projectDigests
    }
}

/// One project's heads digest in a `HydrangeaHeadsFetch`.
public struct HydrangeaProjectHeadsDigest: Sendable, Codable, Hashable {
    public let projectUUID: UUID
    /// `HydrangeaHeadsDigest.digest(of:)` of the project's heads: 32 lowercase hex characters.
    public let digest: String

    public init(projectUUID: UUID, digest: String) {
        self.projectUUID = projectUUID
        self.digest = digest
    }
}

/// Holder→requester: the full head state answering one `fetchHydrangeaHeads`, plus whatever
/// applied-pin proofs this holder can offer for the same projects.
public struct HydrangeaHeadsReply: Sendable, Codable, Equatable {
    public let requestID: String
    public let heads: [HydrangeaHead]
    public let appliedProjectPins: [HydrangeaAppliedProjectPin]
    /// Paging, for a requester that advertised `WireClientCapabilities.canPageHydrangeaHeads`: a
    /// snapshot too large for one frame goes out as `pageCount` replies under one `requestID`,
    /// `pageIndex` 0 first, in order on the one connection. The requester applies the union only
    /// once the last page lands; a connection that drops first leaves nothing applied. A one-page
    /// reply (`pageCount == 1`, the default) encodes neither field, so it is byte-identical to the
    /// unpaged reply an older host sends.
    public let pageIndex: Int
    public let pageCount: Int
    /// Projects whose heads the requester already holds: their digest in the fetch's
    /// `projectDigests` matched this holder's, so their heads are not in `heads`. A project in
    /// neither `heads` nor here is gone, exactly as in a reply without this field, so a requester
    /// or holder that ignores it keeps today's semantics. The requester keeps a listed project's
    /// heads only if their digest, recomputed when it applies the reply, still matches the one it
    /// sent; otherwise it fetches that project again. Rides the last page; omitted when empty.
    public let unchangedProjects: [UUID]

    public init(
        requestID: String, heads: [HydrangeaHead],
        appliedProjectPins: [HydrangeaAppliedProjectPin] = [],
        pageIndex: Int = 0, pageCount: Int = 1, unchangedProjects: [UUID] = []
    ) {
        self.requestID = requestID
        self.heads = heads
        self.appliedProjectPins = appliedProjectPins
        self.pageIndex = pageIndex
        self.pageCount = pageCount
        self.unchangedProjects = unchangedProjects
    }

    /// Whether this reply completes its request: an unpaged reply, or a paged one's last page.
    public var isLastPage: Bool { pageIndex >= pageCount - 1 }

    private enum CodingKeys: String, CodingKey {
        case requestID, heads, appliedProjectPins, pageIndex, pageCount, unchangedProjects
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        requestID = try c.decode(String.self, forKey: .requestID)
        heads = try c.decode([HydrangeaHead].self, forKey: .heads)
        appliedProjectPins = try c.decodeIfPresent(
            [HydrangeaAppliedProjectPin].self, forKey: .appliedProjectPins) ?? []
        pageIndex = try c.decodeIfPresent(Int.self, forKey: .pageIndex) ?? 0
        pageCount = max(1, try c.decodeIfPresent(Int.self, forKey: .pageCount) ?? 1)
        unchangedProjects = try c.decodeIfPresent([UUID].self, forKey: .unchangedProjects) ?? []
    }

    /// Omits `appliedProjectPins` when empty, so a reply carrying no proof is byte-identical to the
    /// pre-slice-3 two-field encoding. The page fields likewise appear only on a paged reply.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(requestID, forKey: .requestID)
        try c.encode(heads, forKey: .heads)
        if !appliedProjectPins.isEmpty {
            try c.encode(appliedProjectPins, forKey: .appliedProjectPins)
        }
        if pageCount > 1 {
            try c.encode(pageIndex, forKey: .pageIndex)
            try c.encode(pageCount, forKey: .pageCount)
        }
        if !unchangedProjects.isEmpty {
            try c.encode(unchangedProjects, forKey: .unchangedProjects)
        }
    }
}

/// Requester→holder: fetch manifest or shard ciphertexts by content address (the verb carries
/// which). Each id is answered individually — `hydrangea{Manifest,Shard}Data` or
/// `hydrangea{Manifest,Shard}Unavailable` — so the requester knows the request is settled when
/// every id has an answer, and a partial holder still serves what it has.
public struct HydrangeaBlobsFetch: Sendable, Codable, Equatable {
    /// §8.1 batching caps: a requester splits larger wants across requests.
    public static let maxManifestIDs = 64
    public static let maxShardIDs = 256

    public let requestID: String
    public let projectUUID: UUID
    public let ids: [String]
    public let formatVersion: Int

    public init(
        requestID: String, projectUUID: UUID, ids: [String],
        formatVersion: Int = HydrangeaFormat.version
    ) {
        self.requestID = requestID
        self.projectUUID = projectUUID
        self.ids = ids
        self.formatVersion = formatVersion
    }
}

/// Holder→requester: one verified ciphertext blob (a manifest or a shard — the tag says
/// which). A shard blob is ≤ 2 MiB + AEAD overhead, one frame, far under the 16 MiB cap.
public struct HydrangeaBlobData: Sendable, Codable, Equatable {
    public let requestID: String
    public let projectUUID: UUID
    public let id: String
    public let blob: Data

    public init(requestID: String, projectUUID: UUID, id: String, blob: Data) {
        self.requestID = requestID
        self.projectUUID = projectUUID
        self.id = id
        self.blob = blob
    }
}

/// Holder→requester: one id this holder can't serve. `notHeld` is the ordinary probing miss
/// (fall through to another holder); a quarantined-on-read blob also answers `notHeld` (§7.2).
public struct HydrangeaBlobUnavailable: Sendable, Codable, Equatable {
    public enum Reason: String, Sendable, Codable {
        case notHeld
        case internalError
        case unsupportedFormat
    }

    public let requestID: String
    /// nil ⇒ the whole request was refused (e.g. `unsupportedFormat`), not one id.
    public let id: String?
    public let reason: Reason

    public init(requestID: String, id: String?, reason: Reason) {
        self.requestID = requestID
        self.id = id
        self.reason = reason
    }
}

/// Requester→holder: window ack for received `hydrangeaShardData` frames (§8.3). The client acks
/// every frame (batched ids allowed); the server sends more only as acks arrive.
public struct HydrangeaShardAck: Sendable, Codable, Equatable {
    public let requestID: String
    public let ids: [String]

    public init(requestID: String, ids: [String]) {
        self.requestID = requestID
        self.ids = ids
    }
}

// MARK: - Lock verbs (§17.5)

/// Remote session → lock authority: acquire (`paths` non-nil) or release (`paths == nil` = all,
/// else partial) in one lock domain. Routed to the host arbitrating the domain (§17.3); the
/// agent-side contract is unchanged — its suspension just spans the wire, answered by
/// `hydrangeaLockDecision` frames correlated on `requestID`.
public struct HydrangeaLockRequest: Sendable, Codable, Equatable {
    public let requestID: String
    public let projectUUID: UUID
    /// The LOCKING §2 `rootRef` (worktree projects) or the trunk branch (nvrsion).
    public let domainRef: String
    public let sessionID: String
    public let paths: [String]?
    /// Release only — the §17.4 fence heads the *landing host* produced (its Hydrangea producer
    /// sharded the landed content before sending this). The authority publishes
    /// `released(paths, requiredHeads)` with them. nil/absent = unfenced (lifecycle/manual);
    /// decode-defaults nil for pre-lock peers' frames.
    public let requiredHeads: [HydrangeaHead]?
    public let formatVersion: Int

    public init(
        requestID: String, projectUUID: UUID, domainRef: String, sessionID: String,
        paths: [String]?, requiredHeads: [HydrangeaHead]? = nil,
        formatVersion: Int = HydrangeaFormat.version
    ) {
        self.requestID = requestID
        self.projectUUID = projectUUID
        self.domainRef = domainRef
        self.sessionID = sessionID
        self.paths = paths
        self.requiredHeads = requiredHeads
        self.formatVersion = formatVersion
    }
}

/// Lock authority → remote session: the correlated outcome for one lock request.
/// For acquire, `queued` is an interim notice and a final `granted`/`cancelled` follows on the
/// same `requestID`. Release answers exactly once with `released`/`refused`; `released` means the
/// authority applied the mutation and its ledger append quiesced, not merely that the frame landed.
public struct HydrangeaLockDecisionMsg: Sendable, Codable, Equatable {
    public enum Outcome: String, Sendable, Codable {
        case granted
        case queued
        case cancelled
        case released
        case refused
    }

    public let requestID: String
    public let projectUUID: UUID
    public let domainRef: String
    public let sessionID: String
    public let outcome: Outcome

    public init(
        requestID: String, projectUUID: UUID, domainRef: String, sessionID: String,
        outcome: Outcome
    ) {
        self.requestID = requestID
        self.projectUUID = projectUUID
        self.domainRef = domainRef
        self.sessionID = sessionID
        self.outcome = outcome
    }
}

// MARK: - Batched, non-waiting lock request (OPT-1.5 wire part)

/// Remote session → lock authority: try to take every path of `paths` in one lock domain for ONE
/// holder (`sessionID`), without waiting. Sent only to a host whose Welcome set
/// `WireCapabilities.canTryAcquireLocks`. Answered by exactly one `hydrangeaLockTryDecision` with
/// the same `requestID`. Never parks and never queues: a path someone else holds is `denied`.
///
/// `authorityEpoch` is carried from the start so the wire form of this message never changes again;
/// a sender that has no epoch to name leaves it nil (it is then omitted from the frame), and a
/// receiver that does not enforce one ignores it.
public struct HydrangeaLockTryRequest: Sendable, Codable, Equatable {
    public let requestID: String
    public let projectUUID: UUID
    /// The LOCKING §2 `rootRef` (worktree projects) or the trunk branch (nvrsion).
    public let domainRef: String
    /// ONE holder for every path of the request.
    public let sessionID: String
    public let paths: [String]
    public let authorityEpoch: UInt64?
    public let formatVersion: Int

    public init(
        requestID: String, projectUUID: UUID, domainRef: String, sessionID: String,
        paths: [String], authorityEpoch: UInt64? = nil,
        formatVersion: Int = HydrangeaFormat.version
    ) {
        self.requestID = requestID
        self.projectUUID = projectUUID
        self.domainRef = domainRef
        self.sessionID = sessionID
        self.paths = paths
        self.authorityEpoch = authorityEpoch
        self.formatVersion = formatVersion
    }
}

/// Lock authority → remote session: the one correlated answer to a `HydrangeaLockTryRequest`.
///
/// Without a `refusal`, `granted` and `denied` are disjoint and their union is the request's
/// normalised path set (duplicates collapsed); a path the holder already held is `granted`. With a
/// `refusal` both are empty and NOTHING was taken. Never interim.
public struct HydrangeaLockTryDecision: Sendable, Codable, Equatable {
    public enum Refusal: String, Sendable, Codable {
        case notAuthority, staleEpoch, tooManyPaths, closing, notPermitted
    }

    public let requestID: String
    public let projectUUID: UUID
    public let domainRef: String
    public let sessionID: String
    public let granted: [String]
    public let denied: [String]
    public let refusal: Refusal?
    public let authorityEpoch: UInt64?

    public init(
        requestID: String, projectUUID: UUID, domainRef: String, sessionID: String,
        granted: [String], denied: [String], refusal: Refusal? = nil,
        authorityEpoch: UInt64? = nil
    ) {
        self.requestID = requestID
        self.projectUUID = projectUUID
        self.domainRef = domainRef
        self.sessionID = sessionID
        self.granted = granted
        self.denied = denied
        self.refusal = refusal
        self.authorityEpoch = authorityEpoch
    }
}

/// Limits of the batched lock request.
public enum HydrangeaLockTryLimits {
    /// The most paths one `HydrangeaLockTryRequest` may name; a longer one is answered
    /// `refusal: .tooManyPaths` and nothing is done. A sender chunks and pipelines the chunks.
    public static let maxPaths = 256
}
