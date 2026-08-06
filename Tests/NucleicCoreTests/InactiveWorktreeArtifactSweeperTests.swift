import Foundation
import Testing

@testable import NucleicCore

@Suite("Inactive worktree artifact sweeper")
struct InactiveWorktreeArtifactSweeperTests {
    @Test func protectsInFlightTurnThenCleansWhenItBecomesInactive() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try repo.write(".gitignore", ".build/\n.env\n")
        try await repo.run(["add", ".gitignore"])
        try await repo.run(["commit", "-m", "ignore build output"])

        let database = try GRDBMetadataStore(path: nil)
        let manager = GitWorktreeManager()
        let project = repo.project()
        try await database.saveProject(project)
        let id = SessionID.generate()
        let worktree = try await manager.create(
            for: id, in: project, base: "main", slug: "swept")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var session = Session(
            id: id, projectID: project.id, backend: .codex, title: "swept",
            status: .running, worktreePath: worktree.path, branch: worktree.branch,
            baseSHA: worktree.baseSHA, transcriptPath: "/tmp/swept.jsonl",
            createdAt: t0, updatedAt: t0)
        try await database.saveSession(session)
        try repo.write(".build/debug/large.o", "large", in: worktree.path)
        try repo.write(".env", "TOKEN=keep-me\n", in: worktree.path)

        let sweeper = InactiveWorktreeArtifactSweeper(
            database: database, worktrees: manager, interval: .seconds(60))
        await sweeper.sweep()
        #expect(FileManager.default.fileExists(atPath: (worktree.path as NSString)
            .appendingPathComponent(".build/debug/large.o")))

        session.status = .awaitingInput
        session.updatedAt = t0.addingTimeInterval(1)
        try await database.saveSession(session)
        await sweeper.sweep()

        #expect(!FileManager.default.fileExists(atPath: (worktree.path as NSString)
            .appendingPathComponent(".build")))
        #expect(repo.read(".env", in: worktree.path) == "TOKEN=keep-me\n")
    }

    @Test func archivedSessionStillWaitsForItsInFlightTurn() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try repo.write(".gitignore", "target/\n")
        try await repo.run(["add", ".gitignore"])
        try await repo.run(["commit", "-m", "ignore target"])

        let database = try GRDBMetadataStore(path: nil)
        let manager = GitWorktreeManager()
        let project = repo.project()
        try await database.saveProject(project)
        let id = SessionID.generate()
        let worktree = try await manager.create(
            for: id, in: project, base: "main", slug: "archived-running")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let session = Session(
            id: id, projectID: project.id, backend: .codex, title: "archived running",
            status: .running, worktreePath: worktree.path, branch: worktree.branch,
            baseSHA: worktree.baseSHA, transcriptPath: "/tmp/archived-running.jsonl",
            archived: true, archivedAt: now, createdAt: now, updatedAt: now)
        try await database.saveSession(session)
        try repo.write("target/debug/app", "large", in: worktree.path)

        let sweeper = InactiveWorktreeArtifactSweeper(database: database, worktrees: manager)
        await sweeper.sweep()

        #expect(FileManager.default.fileExists(atPath: (worktree.path as NSString)
            .appendingPathComponent("target/debug/app")))
    }
}
