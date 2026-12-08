import Foundation
import Testing

@testable import NucleicCore

@Suite("ProjectRelocator — path math + git relink", .hostGitTestTrust)
struct ProjectRelocatorTests {

    // MARK: - rewrite (pure)

    // MARK: - placeholder derivation (pure)

    @Test func placeholderRealURLsSkipsStaleStubsWithDownloadedContent() throws {
        // A `.icloud` stub whose real file already exists is a stale leftover (the content is
        // downloaded) — counting it as pending made the download phase spin with nothing to do,
        // the "stuck at ~50% even though everything is Keep Downloaded" bug.
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-icloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        // Genuinely undownloaded: only the hidden stub is on disk.
        try Data().write(to: URL(fileURLWithPath:
            (dir as NSString).appendingPathComponent(".pending.txt.icloud")))
        // Stale stub: the real file is already present alongside it, so it must be ignored.
        try Data().write(to: URL(fileURLWithPath:
            (dir as NSString).appendingPathComponent(".done.txt.icloud")))
        try "real".write(toFile: (dir as NSString).appendingPathComponent("done.txt"),
                         atomically: true, encoding: .utf8)

        let names = ProjectRelocator.placeholderRealURLs(under: dir).map(\.lastPathComponent)
        #expect(names == ["pending.txt"])
    }

    // MARK: - pending-placeholder classification (pure)

    // MARK: - download-loop decision (pure: monotonic progress + oscillation-proof bail)

    // MARK: - copy + repair + verify on a real worktree

}

@MainActor
@Suite("AppStore.moveProject — end to end", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreMoveTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { session in
            let wtPath = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be-move", model: "m", cwd: wtPath, toolNames: ["Write"])))
                let file = (wtPath as NSString).appendingPathComponent("made.txt")
                try? "by agent\n".write(toFile: file, atomically: true, encoding: .utf8)
                e.emit(.fileChange(FileChange(path: "made.txt", kind: .add)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    @Test func moveRelocatesRepoAndRewritesPaths() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)

        let project = await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main")
        let projectID = try #require(project?.id)
        let sessionID = try await store.createSession(
            in: store.project(projectID)!, title: "make a file", prompt: "go")
        store.openSessionID = sessionID
        await store.awaitOpenSessionSettled()

        let oldWorktree = try #require(await store.sessions(for: projectID).first?.worktreePath)
        #expect(oldWorktree.hasPrefix(GitWorktreeManager.canonical(repo.root)))

        let destParent = (repo.container as NSString).appendingPathComponent("relocated")
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        await store.moveProject(projectID, toParent: URL(fileURLWithPath: destParent))
        await waitFor { !store.moving }

        #expect(store.lastError == nil)
        let newRoot = (destParent as NSString).appendingPathComponent("repo")
        let moved = try #require(store.project(projectID))
        #expect(moved.rootPath == newRoot)

        // Session worktree was rewritten and still works from the new location.
        let newWorktree = try #require(await store.sessions(for: projectID).first?.worktreePath)
        #expect(newWorktree.hasPrefix(newRoot))
        #expect(FileManager.default.fileExists(atPath: newWorktree))
        let status = try await GitRunner().run(["status", "--porcelain"], in: newWorktree)
        #expect(status.ok)

        // Source is gone; new location is a valid repo.
        #expect(!FileManager.default.fileExists(atPath: GitWorktreeManager.canonical(repo.root)))
        let top = try await GitRunner().run(["rev-parse", "--show-toplevel"], in: newRoot)
        #expect(top.ok)
    }

    @Test func moveRejectsNucleicControlProject() async throws {
        // Once a project is under Nucleic Control it can't be moved/released.
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        #expect(project.isNucleicControlled)

        let destParent = (repo.container as NSString).appendingPathComponent("out")
        try FileManager.default.createDirectory(atPath: destParent, withIntermediateDirectories: true)
        await store.moveProject(project.id, toParent: URL(fileURLWithPath: destParent))

        #expect(store.lastError != nil)
        // Untouched — still controlled at its original location.
        #expect(store.project(project.id)?.rootPath == repo.root)
        #expect(store.project(project.id)?.isNucleicControlled == true)
    }
}
