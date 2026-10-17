import Foundation
import HydrangeaTrace

/// One legacy shell-event row as the host hands it to the node: the frozen `nash_event` columns.
/// Named here so a host that links only `HydrangeaNode` can implement the port.
public typealias HydrangeaTraceLegacyRow = HydrangeaTraceLegacyShellRow

/// The host's legacy shell-event table, read for the trace import
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.8). Nucleic implements it over GRDB's `nash_event`;
/// `hydrangead` has no legacy source. Read-only: the import copies, it never moves or deletes.
public protocol HydrangeaTraceLegacyShellSource: Sendable {
    /// This app run's `launch_id`, the one stamped on every row it dual-writes.
    var launchID: String { get }
    /// Identifies the table's contents (the database, not its rows), so an import is never
    /// continued against a different database under the same watermark.
    func fingerprint() async throws -> String
    /// The highest row id, or 0 for an empty table.
    func maxRowID() async throws -> Int64
    /// Every session id with rows, app-scoped origins (`buildrun:*`) excluded: they have no trace.
    func sessions() async throws -> [String]
    /// Up to `limit` of the session's rows with `id > afterRowID`, ascending by id.
    func rows(session: String, afterRowID: Int64, limit: Int) async throws -> [HydrangeaTraceLegacyRow]
}

/// The trace import's own marker (§3.8), in `<durabilityStoreRoot>/hydrangea/trace/import-markers.json`.
///
/// Deliberately **not** a row of `settings/import-markers.json`: that file's rollback gate (SDK
/// design §6.3) requires exactly the eight Phase-7 source ids, and a ninth would change the gate.
/// The envelope fields are §6.2's marker v1 (`source`, `version`, `fingerprint`, `recordCount`,
/// `completedAt`); the rest is the watermark state.
public struct HydrangeaTraceImportMarker: Codable, Sendable, Equatable {
    public static let sourceID = "grdb.nash_event.v35"

    /// One session's import progress.
    public struct Session: Codable, Sendable, Equatable {
        /// Every row of the session with `id ≤ scannedThroughRowID` has been read: imported,
        /// skipped as unreadable, or skipped as a dual-write.
        public var scannedThroughRowID: Int64
        /// Events imported into the session's trace chain.
        public var imported: Int
        /// Rows the converter could not read (as `toRecord()` skips them).
        public var skipped: Int
        /// Rows above the watermark written by a trace-era launch: already ingested live.
        public var dualWrites: Int
        /// The backlog through the watermark is imported and its count verified against the chain.
        public var complete: Bool

        public init(
            scannedThroughRowID: Int64 = 0, imported: Int = 0, skipped: Int = 0,
            dualWrites: Int = 0, complete: Bool = false
        ) {
            self.scannedThroughRowID = scannedThroughRowID
            self.imported = imported
            self.skipped = skipped
            self.dualWrites = dualWrites
            self.complete = complete
        }
    }

    public var source: String
    public var version: Int
    public var fingerprint: String
    /// Events imported, over every session.
    public var recordCount: Int
    /// When the marker was last advanced.
    public var completedAt: Date
    /// `maxRowID()` at first activation. Rows at or below it are the backlog.
    public var importedThroughRowID: Int64
    /// Every launch that ingested shell events into the node live. A row above the watermark from
    /// one of them is a dual-write and is skipped; a row from any other launch was written by a
    /// downgraded build and is imported.
    public var traceLaunchIDs: [String]
    public var sessions: [String: Session]

    public init(
        fingerprint: String, importedThroughRowID: Int64, traceLaunchIDs: [String],
        completedAt: Date, sessions: [String: Session] = [:]
    ) {
        self.source = Self.sourceID
        self.version = 1
        self.fingerprint = fingerprint
        self.recordCount = 0
        self.completedAt = completedAt
        self.importedThroughRowID = importedThroughRowID
        self.traceLaunchIDs = traceLaunchIDs
        self.sessions = sessions
    }
}

/// Reads and writes ``HydrangeaTraceImportMarker`` with the persistence layer's verified atomic
/// document store.
public struct HydrangeaTraceImportMarkerStore: Sendable {
    public let url: URL
    private let store: FileHydrangeaDocumentStore<HydrangeaTraceImportMarker>

    public init(durabilityStoreRoot: URL) {
        self.url = Self.url(durabilityStoreRoot: durabilityStoreRoot)
        self.store = FileHydrangeaDocumentStore(url: url)
    }

    public static func url(durabilityStoreRoot: URL) -> URL {
        durabilityStoreRoot.appendingPathComponent("hydrangea/trace/import-markers.json")
    }

    public func read() async throws -> HydrangeaTraceImportMarker? {
        try await store.read()
    }

    public func write(_ marker: HydrangeaTraceImportMarker) async throws {
        try await store.write(marker)
    }
}
