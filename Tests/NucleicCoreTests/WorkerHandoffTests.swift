import Foundation
import Testing

@testable import NucleicCore

/// LOCKING §11.4 — a worker's edits go home to the chat that spawned it.
///
/// Two shapes, one guarantee. An Orchestra worker inherits the supervisor's checkout, so its
/// edits are already in the supervisor's tree and there is nothing to merge. A blocking worker
/// cuts a worktree of its own — it forks from the parent chat's branch and squash-merges back
/// into it through the merge queue when its run ends, instead of leaving the work stranded on a
/// branch that is archived a line later.
@MainActor
@Suite("Worker edits go home to the parent", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct WorkerHandoffTests {
    private let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }

    /// A store whose every session runs `body` as its turn, given that session's worktree path.
    /// The created `Session` is recorded in `spawned` when it is a worker, which is how these
    /// tests read the worker's wiring (`shipBranch`, `rootRef`, …) after it has been archived.
    private func makeStore(
        repo: GitTestRepo, spawned: LockedBox<[Session]>,
        body: @escaping @Sendable (ScriptedBackend.Emitter, String) async -> Void
    ) -> AppStore {
        AppStore(
            database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container)
                .appendingPathComponent("transcripts"),
            now: now,
            backendFactory: { session in
                if session.spawnedBySessionID != nil {
                    spawned.set(spawned.get() + [session])
                }
                let worktree = session.worktreePath ?? ""
                return ScriptedBackend { emitter, _ in
                    emitter.emit(.sessionStarted(SessionStarted(
                        backendSessionID: "be-\(session.id.rawValue)", model: "worker-model",
                        cwd: worktree, toolNames: ["Write"])))
                    await body(emitter, worktree)
                    emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                    emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                }
            })
    }

    /// A parent chat with a worktree of its own and no turn in flight (empty prompt → no run), so
    /// the only thing that edits during a test is the worker.
    private func makeParent(_ store: AppStore, repo: GitTestRepo) async throws
        -> (project: Project, session: Session)
    {
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let id = try await store.createSession(
            in: project, title: "parent", prompt: "", useWorktree: true)
        return (project, try #require(await store.liveSnapshot(id)).session)
    }

    /// When the parent's branch moved under a worker, the merge is refused rather than forced:
    /// both branches survive and the parent's agent is told which files clash, so it can reconcile
    /// instead of quietly building on work that never landed.
    @Test func conflictingHandoffIsReportedAndLeavesBothBranchesIntact() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let spawned = LockedBox<[Session]>([])
        // The parent's own tree is committed to *during* the worker's turn — the worker forked
        // at session creation, so this is what makes the two branches diverge on one file.
        let parentWorktree = LockedBox<String>("")
        let store = makeStore(repo: repo, spawned: spawned) { emitter, worktree in
            let git = GitRunner()
            let parentDir = parentWorktree.get()
            try? "from the parent\n".write(
                toFile: (parentDir as NSString).appendingPathComponent("shared.txt"),
                atomically: true, encoding: .utf8)
            _ = try? await git.checked(["add", "-A"], in: parentDir)
            _ = try? await git.checked(["commit", "-m", "parent edit"], in: parentDir)
            try? "from the worker\n".write(
                toFile: (worktree as NSString).appendingPathComponent("shared.txt"),
                atomically: true, encoding: .utf8)
            emitter.emit(.fileChange(FileChange(path: "shared.txt", kind: .add)))
            emitter.emit(.assistantText(TextChunk(
                messageID: "a", text: "Wrote shared.txt.", isPartial: false)))
        }
        await store.activateConflictArbitration()
        let (project, parent) = try await makeParent(store, repo: repo)
        parentWorktree.set(try #require(parent.worktreePath))

        let result = await store.runBlockingWorker(
            OrchestraWorkerRequest(task: "write", prompt: "write shared.txt"),
            parent: parent, project: project)
        guard case .completed(_, _, _, let output) = result else {
            Issue.record("expected .completed, got \(result)")
            return
        }

        #expect(output.contains("could NOT merge"))
        #expect(output.contains("shared.txt"))
        // The parent's commit is untouched and its tree is clean — the merge aborted, it didn't
        // half-apply — and the worker's branch still holds its version for reconciliation.
        let parentDir = try #require(parent.worktreePath)
        #expect(repo.read("shared.txt", in: parentDir) == "from the parent\n")
        #expect(try await repo.run(["status", "--porcelain"], in: parentDir).stdout.isEmpty)
        let worker = try #require(spawned.get().first)
        #expect(repo.read("shared.txt", in: worker.worktreePath) == "from the worker\n")
    }
}
