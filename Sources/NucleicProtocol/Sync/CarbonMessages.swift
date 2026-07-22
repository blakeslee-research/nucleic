import Foundation

/// Carbon — the data storage/integrity layer's shard replication vocabulary
/// (docs/CARBON_SHARDING.md). Phase 1 defines only the **shared value types** (stream keys and
/// heads) that the store and, later, the wire verbs both speak; the `ClientMsg`/`HostMsg`
/// cases and capability bits land with phase 3 (spec §8.1) so no envelope tag exists before a
/// peer can be gated on advertising support for it.
///
/// Like the transcript-sync fetch protocol, Carbon has its own format version, independent of
/// `SyncProtocol.version` (which stays 1).
public enum CarbonFormat {
    public static let version = 1
}

/// The stream kinds a project's Carbon data is decomposed into (spec §3). Raw values are the
/// frozen wire/manifest strings — never rename.
public enum CarbonStreamKind: String, Sendable, Codable, CaseIterable {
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
}

/// What a manifest's shard payload concatenates to (spec §6.3).
public enum CarbonPayloadKind: String, Sendable, Codable {
    case gitPack
    case jsonlSegment
    case lockEvent
}

/// Identifies one manifest chain: a project's stream, optionally scoped to a session
/// (spec §2, §8.1). `sessionID == nil` is the per-project chain of that stream (the base
/// `history` chain; a lock ledger keys its domain ref via the manifest's `branch` field).
public struct CarbonStreamKey: Sendable, Codable, Hashable {
    public let projectUUID: UUID
    public let stream: CarbonStreamKind
    public let sessionID: String?

    public init(projectUUID: UUID, stream: CarbonStreamKind, sessionID: String? = nil) {
        self.projectUUID = projectUUID
        self.stream = stream
        self.sessionID = sessionID
    }
}

/// The newest manifest of a stream a member holds — gossiped as *state*, not an event, so a
/// missed push is irrelevant (spec §2, §8.2). Advancing a head is fenced by the §10 rule
/// (`CarbonShardStore.advanceHead`): `(generation, seq)` may only increase.
public struct CarbonHead: Sendable, Codable, Equatable {
    public let key: CarbonStreamKey
    public let manifestID: String
    public let ownerGeneration: UInt64
    public let snapshotSeq: UInt64
    /// The holder stores this chain's blobs but lacks the project key (spec §4.3) — it can
    /// mirror, not restore; the owner surfaces it. Decode-defaults to `false`.
    public let keyMissing: Bool

    public init(
        key: CarbonStreamKey, manifestID: String, ownerGeneration: UInt64,
        snapshotSeq: UInt64, keyMissing: Bool = false
    ) {
        self.key = key
        self.manifestID = manifestID
        self.ownerGeneration = ownerGeneration
        self.snapshotSeq = snapshotSeq
        self.keyMissing = keyMissing
    }

    private enum CodingKeys: String, CodingKey {
        case key, manifestID, ownerGeneration, snapshotSeq, keyMissing
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(CarbonStreamKey.self, forKey: .key)
        manifestID = try c.decode(String.self, forKey: .manifestID)
        ownerGeneration = try c.decode(UInt64.self, forKey: .ownerGeneration)
        snapshotSeq = try c.decode(UInt64.self, forKey: .snapshotSeq)
        keyMissing = try c.decodeIfPresent(Bool.self, forKey: .keyMissing) ?? false
    }
}
