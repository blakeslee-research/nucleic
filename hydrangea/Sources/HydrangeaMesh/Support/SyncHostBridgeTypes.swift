// Extraction shim: supplies the three app-fused types named by SyncHostBridge. Each declaration
// below is copied verbatim from its stated monorepo origin so the bridge remains convergent.
import Foundation
import HydrangeaProtocol

// Provenance: Sources/NucleicCore/Transcript.swift:3-67.
/// Line 0 of every transcript file (BACKEND_PROTOCOL §6).
public struct SessionHeader: Sendable, Codable, Equatable {
    /// The current transcript format version stamped on new headers.
    public static let currentVersion = 1
    /// The highest header version this build can read. A session-transfer import rejects a
    /// transcript whose `version` exceeds this (the `versionMismatch` reject) — this is the
    /// first consumer of transcript versioning (mesh P5). Bump alongside `currentVersion` when
    /// a format change stays readable; leave it behind only for a genuinely breaking change.
    public static let maxSupported = 1

    public let version: Int
    public let sessionID: SessionID
    public let backend: BackendID
    public var backendSessionID: String?
    public let worktree: WorktreePath
    public let model: String?
    public let nativeTranscriptPath: String?
    public let createdAt: Date
    /// Monotonic count of reverts (undo) this transcript has undergone. A revert resets the seq
    /// counter (`TranscriptWriter.truncate`), so seqs only identify content *within* one epoch;
    /// stamping the epoch on line 0 makes the file self-describing — a mirror synced via a full
    /// fetch (which ships this header verbatim) holds the epoch on disk, a re-serving holder
    /// propagates it, and a session transfer carries it to the new owner. `nil` = written before
    /// the field existed (equivalent to 0: never reverted, or provenance unknown). Optional and
    /// version-neutral (`version` stays 1) so old builds read new files and vice versa.
    public var revertEpoch: UInt64?

    public init(
        version: Int = 1,
        sessionID: SessionID,
        backend: BackendID,
        backendSessionID: String? = nil,
        worktree: WorktreePath,
        model: String? = nil,
        nativeTranscriptPath: String? = nil,
        createdAt: Date,
        revertEpoch: UInt64? = nil
    ) {
        self.version = version
        self.sessionID = sessionID
        self.backend = backend
        self.backendSessionID = backendSessionID
        self.worktree = worktree
        self.model = model
        self.nativeTranscriptPath = nativeTranscriptPath
        self.createdAt = createdAt
        self.revertEpoch = revertEpoch
    }

    /// Encode/decode the header for the wire (full-transcript mesh sync carries it as opaque
    /// `Data` in `TranscriptFetchComplete.headerJSON`, since the wire layer can't name this type).
    /// The exact bytes needn't match line 0 — the receiver re-encodes via `TranscriptWriter` — so
    /// a plain iso8601 JSON coder suffices.
    public func encodedForWire() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decodeFromWire(_ data: Data) throws -> SessionHeader {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SessionHeader.self, from: data)
    }
}

// Provenance: Sources/NucleicCore/Cast/CastPersistence.swift:12-34.
/// The tip of one (origin, channel) this device holds — what a catch-up serve iterates and what
/// a subscriber sends as its cursors (`CastCursor(afterSeq: tipSeq)`).
public struct CastTip: Sendable, Equatable {
    public let originHostID: String
    public let channel: String
    public let mode: CastMode
    /// Highest retained `castSeq`.
    public let tipSeq: UInt64
    /// Lowest retained `castSeq` — the retention floor. A stream subscriber whose cursor is
    /// below `floorSeq - 1` has an unrecoverable gap here (⇒ `reset`).
    public let floorSeq: UInt64

    public init(
        originHostID: String, channel: String, mode: CastMode,
        tipSeq: UInt64, floorSeq: UInt64
    ) {
        self.originHostID = originHostID
        self.channel = channel
        self.mode = mode
        self.tipSeq = tipSeq
        self.floorSeq = floorSeq
    }
}

// Provenance: Sources/NucleicCore/Transfer/SessionTransferCoordinator.swift:4-18.
/// A session-transfer failure, source side (mesh P5).
public enum SessionTransferError: Error, Sendable, Equatable {
    /// The destination rejected the offer (or later staging) with a typed reason.
    case rejected(TransferRejectReason, message: String)
    /// The channel dropped mid-transfer.
    case disconnected(String)
    /// The destination sent an out-of-sequence reply.
    case unexpectedReply
    /// This session already has an active transfer.
    case alreadyTransferring(SessionID)
    /// The transfer completed and the source session was tombstoned, but the destination never
    /// acked the commit before the channel dropped. The session is safely moved (archived +
    /// moved-to marker) and NOT running here; a reconnect re-sends the idempotent commit.
    case committedButUnconfirmed
}
