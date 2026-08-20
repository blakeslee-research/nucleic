import Foundation
import HydrangeaProtocol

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
