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

    private var root: URL?
    private var stores: [ProjectID: KnowledgeStore] = [:]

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

    /// Forgets the project's store and deletes its data directory. Best-effort by design: this
    /// runs as part of deleting a project, and a knowledge file that refuses to unlink must not
    /// abort that.
    public func removeStore(for projectID: ProjectID) async {
        if let store = stores.removeValue(forKey: projectID) {
            // Close before unlinking: a detached close would race the delete, leaving SQLite
            // writing WAL/shm files back into a directory we just removed.
            try? await store.close()
        }
        try? FileManager.default.removeItem(at: directory(for: projectID))
    }

    /// `<data root>/projects/<projectID>/knowledge.sqlite`.
    public func databasePath(for projectID: ProjectID) -> String {
        directory(for: projectID).appendingPathComponent("knowledge.sqlite").path
    }

    private func directory(for projectID: ProjectID) -> URL {
        if let root {
            return root
                .appendingPathComponent("projects", isDirectory: true)
                .appendingPathComponent(projectID.rawValue, isDirectory: true)
        }
        return NucleicPaths.projectDataDirectory(for: projectID.rawValue)
    }
}
