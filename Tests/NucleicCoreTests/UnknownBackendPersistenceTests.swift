import Foundation
import GRDB
import Testing

@testable import NucleicCore

/// A stored session whose backend id this build does not know (A2 P10, owner decision 2): the store
/// never retargets it at another backend, keeps its row byte for byte, surfaces it at restore with
/// the not-installed text, and deletes it with its project.
@MainActor
@Suite("Unknown stored backend ids", .isolatedContainerSettings)
struct UnknownBackendPersistenceTests {
    private static let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
    private nonisolated static let futureBackend = "future-agent"

    private func makeProject() -> Project {
        Project(
            id: .generate(), name: "demo", rootPath: "/repos/demo",
            defaultBranch: "main", defaultBackend: .claudeCode,
            worktreeBase: nil, setupScript: nil, setupPolicy: .warn, createdAt: Self.now())
    }

    private func makeSession(projectID: ProjectID, title: String) -> Session {
        Session(
            id: .generate(), projectID: projectID, backend: .codex,
            backendSessionID: "be-1", title: title, status: .awaitingInput,
            worktreePath: "/wt/x", branch: "feature/x", baseSHA: "abc123",
            model: "gpt", effort: "high", lastSeq: 7, transcriptPath: "/t/x.jsonl",
            createdAt: Self.now(), updatedAt: Self.now())
    }

    /// Rewrite a row's backend column the way a newer build (or a peer) would have stored it.
    private func storeUnknownBackend(_ id: SessionID, in store: GRDBMetadataStore) async throws {
        try await store.writer.write { db in
            try db.execute(
                sql: "UPDATE session SET backend = ? WHERE id = ?",
                arguments: [Self.futureBackend, id.rawValue])
        }
    }

    private func row(_ id: SessionID, in store: GRDBMetadataStore) async throws -> [String: DatabaseValue]? {
        try await store.writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM session WHERE id = ?", arguments: [id.rawValue])
                .map { Dictionary(uniqueKeysWithValues: $0) }
        }
    }

    @Test func anUnknownBackendIsNeverRetargetedAndItsRowSurvivesALoadSaveCycle() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let project = makeProject()
        try await store.saveProject(project)
        let unknown = makeSession(projectID: project.id, title: "from a newer build")
        var known = makeSession(projectID: project.id, title: "ordinary")
        try await store.saveSession(unknown)
        try await store.saveSession(known)
        try await storeUnknownBackend(unknown.id, in: store)
        let stored = try #require(try await row(unknown.id, in: store))

        // Not a Session, so never handed another backend.
        #expect(try await store.loadSession(id: unknown.id) == nil)
        #expect(try await store.loadAllSessions().map(\.id) == [known.id])
        #expect(try await store.loadSessions(projectID: project.id).map(\.id) == [known.id])
        #expect(try await store.loadUnavailableBackendSessions() == [
            GRDBMetadataStore.UnavailableBackendSession(
                id: unknown.id, projectID: project.id, title: "from a newer build",
                backend: Self.futureBackend),
        ])

        // A full load/save cycle of everything the store hands out leaves the row untouched.
        for session in try await store.loadAllSessions() {
            try await store.saveSession(session)
        }
        known.title = "renamed"
        try await store.saveSession(known)
        #expect(try await row(unknown.id, in: store) == stored)
        #expect(stored["backend"] == Self.futureBackend.databaseValue)
    }

    @Test func deletingTheProjectDeletesItsUnknownBackendRows() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let onlyUnknown = makeProject()
        let other = makeProject()
        try await store.saveProject(onlyUnknown)
        try await store.saveProject(other)
        let gone = makeSession(projectID: onlyUnknown.id, title: "unknown, deleted")
        let kept = makeSession(projectID: other.id, title: "unknown, other project")
        try await store.saveSession(gone)
        try await store.saveSession(kept)
        try await storeUnknownBackend(gone.id, in: store)
        try await storeUnknownBackend(kept.id, in: store)

        try await store.deleteProject(id: onlyUnknown.id)

        // The project that had only unknown-backend rows leaves no orphan behind.
        let remaining = try await store.writer.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM session WHERE project_id = ?",
                arguments: [onlyUnknown.id.rawValue])
        }
        #expect(remaining == 0)
        #expect(try await store.loadUnavailableBackendSessions().map(\.id) == [kept.id])
        #expect(try await store.loadProjects().map(\.id) == [other.id])
    }

    @Test func aRestoreSurfacesTheUnknownBackendWithTheNotInstalledText() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: Self.now)

        let database = try GRDBMetadataStore(path: dbPath)
        let first = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: Self.now
        ) { _ in
            ScriptedBackend { e, _ in
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let project = try #require(
            await first.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await first.createSession(in: project, title: "newer", prompt: "go")
        first.openSessionID = sessionID
        await first.awaitOpenSessionSettled()
        try await storeUnknownBackend(sessionID, in: database)
        let stored = try #require(try await row(sessionID, in: database))

        let second = AppStore(
            database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
            transcriptsDir: transcriptsDir, now: Self.now
        ) { _ in nil }
        await second.loadProjects()
        await second.loadSessions()

        #expect(second.lastError == "newer: future-agent is not installed on this host")
        #expect(!second.summaries.contains { $0.id == sessionID })
        #expect(try await row(sessionID, in: database) == stored)
    }
}
