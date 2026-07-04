import Foundation
import CryptoKit
import NucleicProtocol

/// SHA-256 hex of some bytes — the transfer manifest's per-item integrity check.
enum TransferHash {
    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Stream a file through SHA-256 without loading it whole (transcripts/bundles can be large).
    static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// A reply the source coordinator observes from the destination during a transfer. The
/// production adapter maps `SyncClient.Event` transfer cases (and connection loss) onto these;
/// the loopback test maps the importer's `HostMsg` replies onto them.
public enum TransferReply: Sendable, Equatable {
    case accept(TransferAccept)
    case reject(TransferReject)
    case ready(String)
    case committed(String)
    case chunkAck(TransferChunkAck)
    /// The channel dropped mid-transfer (peer offline / revoked). Carries a human reason.
    case disconnected(String)
}

/// The source's channel to the destination: send transfer verbs (as `ClientMsg`, since the
/// source is a client of the destination) and observe replies. In production this wraps the
/// `SyncClient` `PeerClient` holds for the destination Mac; in tests it's an in-memory loopback
/// to a `SessionTransferImporter`.
public protocol TransferChannel: Sendable {
    func send(_ msg: ClientMsg) async
    func replies() -> AsyncStream<TransferReply>
}

/// What the destination importer needs from its host app to resolve, place, and activate an
/// incoming session — kept behind a protocol so the importer is testable without `AppStore`.
public protocol TransferImportEnvironment: Sendable {
    /// Resolve an incoming project descriptor to a local project (by UUID, root commit, or
    /// normalized remote). Nil ⇒ the destination doesn't have the project (`projectNotFound`).
    func resolveProject(_ descriptor: ProjectDescriptor) async -> Project?
    /// The directory session transcripts live under on this Mac (`…/Nucleic/sessions`).
    var transcriptsDir: URL { get }
    /// Where the native agent transcript should be placed for a staged session (claude-home +
    /// cwd-derived dir), or nil if this destination can't host it (⇒ fresh-context fallback).
    func nativeTranscriptDestination(
        session: Session, project: Project, worktreePath: String, backendSessionID: String
    ) -> URL?
    /// Activate a freshly-imported session: build its controller and broadcast its arrival.
    func didActivateTransferredSession(_ session: Session) async
}
