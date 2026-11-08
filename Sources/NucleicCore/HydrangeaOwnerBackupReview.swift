import Foundation
import Observation
import HydrangeaProtocol

// B9 owner decision (2026-11-08): a returning old owner's uncommitted-work backups are exempt
// from mirror-backup pruning (14 days / 1 GiB) until the user acknowledges them. This file is
// the app's side of that: the small protocol the Mesh Viewer's "Owner backups" section is built
// against, the value it shows, and a view model with the section's rules. The node implements
// `HydrangeaOwnerBackupSource` (B9 W4, T2: the backup marker and the acknowledge call); until it
// does, `HydrangeaNoOwnerBackups` answers an empty list and the section stays hidden.

/// One backup of a former owner's uncommitted work, taken when the session came back to this Mac
/// as a mirror and its worktree held changes the new owner's tree did not have. Exempt from
/// pruning until acknowledged.
public struct HydrangeaOwnerBackup: Sendable, Equatable, Identifiable {
    /// Stable key the node recognises: names one backup for `acknowledge` and `discard`.
    public var id: String
    /// The session whose worktree the backup came from.
    public var sessionID: SessionID
    /// The backup's directory on this Mac, for Reveal in Finder.
    public var path: String
    /// How many files it holds, and their total size.
    public var pathCount: Int
    public var bytes: Int64
    /// When the backup was taken.
    public var createdAt: Date

    public init(
        id: String, sessionID: SessionID, path: String, pathCount: Int, bytes: Int64,
        createdAt: Date
    ) {
        self.id = id
        self.sessionID = sessionID
        self.path = path
        self.pathCount = pathCount
        self.bytes = bytes
        self.createdAt = createdAt
    }
}

/// What the app needs from the node to review owner backups. **T2 implements this** on
/// `HydrangeaNode` (and `AppStore` wraps it).
public protocol HydrangeaOwnerBackupSource: Sendable {
    /// The backups still waiting for the user (not acknowledged), any order. Empty when there are
    /// none or before the node exists.
    func ownerBackups() async -> [HydrangeaOwnerBackup]
    /// Keep: the user has seen the backup. It is no longer listed here and falls under the
    /// ordinary backup pruning again; its files are not touched. False when `id` is unknown.
    func acknowledgeOwnerBackup(id: String) async -> Bool
    /// Discard: deletes the backup's files and forgets it. False when `id` is unknown or the
    /// files could not be removed (the backup then stays listed).
    func discardOwnerBackup(id: String) async -> Bool
}

/// The source before the node implements it: nothing to review.
public struct HydrangeaNoOwnerBackups: HydrangeaOwnerBackupSource {
    public init() {}
    public func ownerBackups() async -> [HydrangeaOwnerBackup] { [] }
    public func acknowledgeOwnerBackup(id: String) async -> Bool { false }
    public func discardOwnerBackup(id: String) async -> Bool { false }
}

/// The Owner backups section's state and rules, without a window.
@MainActor
@Observable
public final class HydrangeaOwnerBackupReviewModel {
    public struct Row: Equatable, Identifiable, Sendable {
        public var backup: HydrangeaOwnerBackup
        public var title: String
        public var id: String { backup.id }
        /// "12 files · 3.4 MB".
        public var detail: String {
            let files = "\(backup.pathCount) file\(backup.pathCount == 1 ? "" : "s")"
            return files + " · " + HydrangeaOwnerBackupReviewModel.byteString(backup.bytes)
        }
    }

    public private(set) var rows: [Row] = []
    /// Ids with a keep or discard in flight, so a double tap acts once.
    public private(set) var busy: Set<String> = []

    private let source: any HydrangeaOwnerBackupSource
    private let titleFor: @MainActor (SessionID) -> String

    public init(
        source: any HydrangeaOwnerBackupSource,
        title: @escaping @MainActor (SessionID) -> String = { $0.short }
    ) {
        self.source = source
        self.titleFor = title
    }

    public var isEmpty: Bool { rows.isEmpty }

    /// "2 backups · 14 files · 3.4 MB · kept until you decide".
    public var summary: String {
        let files = rows.reduce(0) { $0 + $1.backup.pathCount }
        let bytes = rows.reduce(Int64(0)) { $0 + $1.backup.bytes }
        return "\(rows.count) backup\(rows.count == 1 ? "" : "s") · "
            + "\(files) file\(files == 1 ? "" : "s") · " + Self.byteString(bytes)
            + " · kept until you decide"
    }

    /// Re-reads the source: newest first, ties by id.
    public func refresh() async {
        let backups = await source.ownerBackups()
        rows = backups
            .sorted { ($0.createdAt, $1.id) > ($1.createdAt, $0.id) }
            .map { Row(backup: $0, title: titleFor($0.sessionID)) }
        busy.formIntersection(Set(rows.map(\.id)))
    }

    /// Keep: acknowledges the backup (it leaves the list; pruning applies to it again).
    public func keep(_ id: String) async {
        guard busy.insert(id).inserted else { return }
        _ = await source.acknowledgeOwnerBackup(id: id)
        busy.remove(id)
        await refresh()
    }

    /// Discard: the node deletes the files. The row goes only if the node says it did.
    @discardableResult
    public func discard(_ id: String) async -> Bool {
        guard busy.insert(id).inserted else { return false }
        let removed = await source.discardOwnerBackup(id: id)
        busy.remove(id)
        await refresh()
        return removed
    }

    /// Decimal units, as Finder shows them.
    nonisolated static func byteString(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
