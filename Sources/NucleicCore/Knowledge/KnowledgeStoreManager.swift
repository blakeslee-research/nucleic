import Foundation
import HydrangeaProtocol

/// Owns one ``KnowledgeStore`` per project and hands it out on demand.
///
/// The knowledge graph is deliberately *not* in the shared metadata store: a project's graph is
/// its own artifact, so it lives in its own SQLite file under the project's data directory, where
/// it can be deleted with the project, copied with the project, or inspected on its own. This
/// actor is what keeps that one-file-per-project rule from turning into a pile of duplicate
/// connections — every caller for a given project gets the same store.
public actor KnowledgeStoreManager {
    /// The process-wide instance. Tool handlers reach for this rather than threading a manager
    /// through every call site.
    public static let shared = KnowledgeStoreManager()

    private let writeVerdictLock = NSLock()
    private nonisolated(unsafe) var writeVerdict: DataRootFormatVersion.Verdict = .writable

    public nonisolated var writesEnabled: Bool {
        writeVerdictLock.lock()
        defer { writeVerdictLock.unlock() }
        return !writeVerdict.isReadOnly
    }

    public nonisolated func setDataRootVerdict(_ verdict: DataRootFormatVersion.Verdict) {
        writeVerdictLock.lock()
        defer { writeVerdictLock.unlock() }
        writeVerdict = verdict
    }

    private nonisolated func requireWritesEnabled() throws {
        writeVerdictLock.lock()
        defer { writeVerdictLock.unlock() }
        try writeVerdict.requireWritable()
    }

    private var root: URL?
    private var stores: [ProjectID: KnowledgeStore] = [:]

    /// A process-wide default root, consulted when an instance has no root of its own and before
    /// the real Application Support tree. **Test-only**: the shipped app never sets it, so its
    /// default (``NucleicPaths``) is unchanged. A test bundle sets it once at process start so the
    /// `shared` instance — which AppStore, the misroute check and the Obsidian sync all reach for —
    /// cannot create `knowledge.sqlite` files under the owner's `~/Library/Application Support`
    /// (308 of them, never closed, were most of the descriptors in the 2026-10-21 EMFILE cascade).
    ///
    /// A lock-guarded static rather than actor state so a synchronous process guard can install
    /// it before the first test body runs, and so ``setRootDirectory(_:)`` with `nil` falls back
    /// to it instead of to the real tree.
    private static let processRootLock = NSLock()
    private nonisolated(unsafe) static var processRoot: URL?

    public static func setProcessRootDirectory(_ directory: URL?) {
        processRootLock.lock()
        defer { processRootLock.unlock() }
        processRoot = directory?.standardizedFileURL
    }

    public static var processRootDirectory: URL? {
        processRootLock.lock()
        defer { processRootLock.unlock() }
        return processRoot
    }

    public init() {}

    /// Redirects every project directory under `directory`, for tests that must not touch the real
    /// Application Support tree. Drops any stores already opened under the previous root, so a
    /// redirect mid-flight cannot leave a stale handle pointing at the old location.
    public func setRootDirectory(_ directory: URL?) {
        guard directory?.standardizedFileURL != root?.standardizedFileURL else { return }
        root = directory?.standardizedFileURL
        stores.removeAll()
    }

    /// The store for `projectID`, opening (and migrating) it on first use.
    public func store(for projectID: ProjectID) throws -> KnowledgeStore {
        try requireWritesEnabled()
        if let existing = stores[projectID] { return existing }
        let store = try KnowledgeStore(databasePath: databasePath(for: projectID))
        stores[projectID] = store
        return store
    }

    /// Read the file-anchor index when this project already has a graph. Unlike `store(for:)`, an
    /// absent graph stays absent, so merely checking for a misrouted prompt does not create empty
    /// project data directories for every project in the sidebar.
    public func existingAnchorPaths(for projectID: ProjectID) async throws -> [String] {
        if let existing = stores[projectID] { return try await existing.anchorPaths() }
        guard FileManager.default.fileExists(atPath: databasePath(for: projectID)) else { return [] }
        return try await store(for: projectID).anchorPaths()
    }

    /// Closes and forgets the given projects' open stores without touching their files. For test
    /// teardown: the process-wide `shared` instance caches every store for the life of the
    /// process, and each holds three descriptors (`knowledge.sqlite`, `-wal`, `-shm`). A later
    /// `store(for:)` simply reopens the file.
    public func evictStores(for projectIDs: [ProjectID]) async {
        for projectID in projectIDs {
            if let store = stores.removeValue(forKey: projectID) {
                try? await store.close()
            }
        }
    }

    /// Closes every open store and clears the cache, leaving the files in place. Idempotent.
    public func closeAll() async {
        let open = stores
        stores.removeAll()
        for store in open.values {
            try? await store.close()
        }
    }

    /// Forgets the project's store and deletes its data directory. Best-effort by design: this
    /// runs as part of deleting a project, and a knowledge file that refuses to unlink must not
    /// abort that.
    public func removeStore(for projectID: ProjectID) async {
        guard writesEnabled else { return }
        if let store = stores.removeValue(forKey: projectID) {
            // Close before unlinking: a detached close would race the delete, leaving SQLite
            // writing WAL/shm files back into a directory we just removed.
            try? await store.close()
        }
        try? FileManager.default.removeItem(at: projectDirectory(for: projectID))
    }

    /// `<data root>/projects/<projectID>/knowledge.sqlite`.
    public func databasePath(for projectID: ProjectID) -> String {
        projectDirectory(for: projectID).appendingPathComponent("knowledge.sqlite").path
    }

    /// The project's data directory: instance root, then the process root, then `NucleicPaths`.
    public func projectDirectory(for projectID: ProjectID) -> URL {
        Self.projectDirectory(for: projectID, instanceRoot: root, processRoot: Self.processRootDirectory)
    }

    /// The same resolution with both roots given, so a test can see the shipped default without
    /// touching the process-global root.
    public static func projectDirectory(
        for projectID: ProjectID, instanceRoot: URL?, processRoot: URL?
    ) -> URL {
        if let root = instanceRoot ?? processRoot {
            return root
                .appendingPathComponent("projects", isDirectory: true)
                .appendingPathComponent(projectID.rawValue, isDirectory: true)
        }
        return NucleicPaths.projectDataDirectory(for: projectID.rawValue)
    }
}
