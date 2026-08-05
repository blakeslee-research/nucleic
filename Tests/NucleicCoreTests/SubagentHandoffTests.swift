import Foundation
import Testing

@testable import NucleicCore

/// LOCKING §11.4 — a subagent's edits go home to the chat that spawned it.
///
/// Two shapes, one guarantee. An Orchestra worker inherits the supervisor's checkout, so its
/// edits are already in the supervisor's tree and there is nothing to merge. A blocking subagent
/// cuts a worktree of its own — it forks from the parent chat's branch and squash-merges back
/// into it through the merge queue when its run ends, instead of leaving the work stranded on a
/// branch that is archived a line later.
@MainActor
@Suite("Subagent work goes home to its parent", .serialized, .isolatedContainerSettings)
struct SubagentHandoffTests {
    private let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }

    /// A store whose every session runs `body` as its turn, given that session's worktree path.
    /// The created `Session` is recorded in `spawned` when it is a subagent, which is how these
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
    /// the only thing that edits during a test is the subagent.
    private func makeParent(_ store: AppStore, repo: GitTestRepo) async throws
        -> (project: Project, session: Session)
    {
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let id = try await store.createSession(
            in: project, title: "parent", prompt: "", useWorktree: true)
        return (project, try #require(await store.liveSnapshot(id)).session)
    }

    /// The whole point: a blocking subagent's file edit ends up in the parent chat's worktree the
    /// moment the subagent finishes — merged into the parent's branch, not the project default —
    /// and the parent's agent is told so in the tool result it reads.
    @Test func blockingSubagentEditsLandInTheParentsWorktree() async throws {
        let repo = try await GitTestRepo(controlled: true)  // autoship/handoff need Control
        defer { repo.cleanup() }
        let spawned = LockedBox<[Session]>([])
        let store = makeStore(repo: repo, spawned: spawned) { emitter, worktree in
            try? "from the subagent\n".write(
                toFile: (worktree as NSString).appendingPathComponent("worker.txt"),
                atomically: true, encoding: .utf8)
            emitter.emit(.fileChange(FileChange(path: "worker.txt", kind: .add)))
            emitter.emit(.assistantText(TextChunk(
                messageID: "a", text: "Wrote worker.txt.", isPartial: false)))
        }
        await store.activateConflictArbitration()  // wires the merge queue's integrator
        let (project, parent) = try await makeParent(store, repo: repo)
        let parentWorktree = try #require(parent.worktreePath)
        let parentBranch = try #require(parent.branch)

        let result = await store.runBlockingSubagent(
            OrchestraSubagentRequest(task: "write", prompt: "write worker.txt"),
            parent: parent, project: project)
        guard case .completed(_, _, _, let output) = result else {
            Issue.record("expected .completed, got \(result)")
            return
        }

        // The edit is in the parent's checkout, on the parent's branch — the guarantee.
        #expect(repo.read("worker.txt", in: parentWorktree) == "from the subagent\n")
        let head = try await repo.revParse("HEAD", in: parentWorktree)
        #expect(try await repo.revParse(parentBranch) == head)
        // …and the parent's agent reads where it went, not just the worker's reply.
        #expect(output.contains("Wrote worker.txt."))
        #expect(output.contains("merged this subagent's edits into \(parentBranch)"))
    }

    /// The wiring that makes the merge land in the right place: the subagent forks from the parent
    /// chat's branch and carries an explicit `shipBranch` back to it — a per-session override,
    /// because a project-wide `autoShipBranch` would otherwise outrank the parent ref. Naming the
    /// parent's branch as the base also makes it a nested child in the lock model (§3.2).
    @Test func blockingSubagentForksFromAndShipsBackToTheParentBranch() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let spawned = LockedBox<[Session]>([])
        let store = makeStore(repo: repo, spawned: spawned) { emitter, _ in
            emitter.emit(.assistantText(TextChunk(
                messageID: "a", text: "Nothing to do.", isPartial: false)))
        }
        await store.activateConflictArbitration()
        let (project, parent) = try await makeParent(store, repo: repo)

        _ = await store.runBlockingSubagent(
            OrchestraSubagentRequest(task: "look", prompt: "just look around"),
            parent: parent, project: project)

        let worker = try #require(spawned.get().first)
        #expect(worker.spawnedBySessionID == parent.id)
        #expect(worker.shipBranch == parent.branch)
        #expect(worker.parentRef == parent.branch)
        #expect(worker.rootRef == parent.rootRef)  // contends with the parent's tree, not its own
        #expect(worker.parentSessionID == parent.id)
        #expect(worker.worktreePath != parent.worktreePath)  // a checkout of its own
        #expect(worker.branch != parent.branch)
        #expect(worker.baseSHA != nil)  // …with a real fork point, unlike an Orchestra worker
        // A subagent that edited nothing merges nothing, and says nothing about merging.
        #expect(await store.landSubagentWork(worker.id) == nil)
    }

    /// An Orchestra worker shares the supervisor's checkout (§11.1), so the handoff is a no-op:
    /// its edits are in the supervisor's tree already and it has no branch of its own to merge.
    /// That is the structural half of the guarantee — nothing to ship, nothing to report.
    @Test func inheritingOrchestraWorkerHasNothingToShipBecauseItAlreadyWroteHome() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let spawned = LockedBox<[Session]>([])
        let store = makeStore(repo: repo, spawned: spawned) { _, _ in }
        await store.activateConflictArbitration()
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        // Park the worker before it can run: one slot, already taken. The assertions are about a
        // live worker's topology, and a parked worker keeps its controller for `landSubagentWork`.
        store.defaultOrchestraMaxConcurrentWorkers = 1
        #expect(await store.acquireOrchestraWorkerSlot())
        let supervisorID = try await store.createSession(
            in: project, title: "supervisor", prompt: "",
            effort: OrchestrationMode.effortSentinel)
        let supervisor = try #require(await store.liveSnapshot(supervisorID)).session

        let result = await store.spawnOrchestraSubagent(
            OrchestraSubagentRequest(task: "work", prompt: "do it"),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        let worker = try #require(await store.liveSnapshot(workerID)).session
        #expect(worker.worktreePath == supervisor.worktreePath)
        #expect(worker.branch == supervisor.branch)

        // Even with real edits sitting in the shared checkout, there is nothing to hand over.
        try repo.write("shared.txt", "by the worker\n", in: worker.worktreePath)
        #expect(await store.landSubagentWork(workerID) == nil)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// When the parent's branch moved under a subagent, the merge is refused rather than forced:
    /// both branches survive and the parent's agent is told which files clash, so it can reconcile
    /// instead of quietly building on work that never landed.
    @Test func conflictingHandoffIsReportedAndLeavesBothBranchesIntact() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let spawned = LockedBox<[Session]>([])
        // The parent's own tree is committed to *during* the subagent's turn — the subagent forked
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
            try? "from the subagent\n".write(
                toFile: (worktree as NSString).appendingPathComponent("shared.txt"),
                atomically: true, encoding: .utf8)
            emitter.emit(.fileChange(FileChange(path: "shared.txt", kind: .add)))
            emitter.emit(.assistantText(TextChunk(
                messageID: "a", text: "Wrote shared.txt.", isPartial: false)))
        }
        await store.activateConflictArbitration()
        let (project, parent) = try await makeParent(store, repo: repo)
        parentWorktree.set(try #require(parent.worktreePath))

        let result = await store.runBlockingSubagent(
            OrchestraSubagentRequest(task: "write", prompt: "write shared.txt"),
            parent: parent, project: project)
        guard case .completed(_, _, _, let output) = result else {
            Issue.record("expected .completed, got \(result)")
            return
        }

        #expect(output.contains("could NOT merge"))
        #expect(output.contains("shared.txt"))
        // The parent's commit is untouched and its tree is clean — the merge aborted, it didn't
        // half-apply — and the subagent's branch still holds its version for reconciliation.
        let parentDir = try #require(parent.worktreePath)
        #expect(repo.read("shared.txt", in: parentDir) == "from the parent\n")
        #expect(try await repo.run(["status", "--porcelain"], in: parentDir).stdout.isEmpty)
        let worker = try #require(spawned.get().first)
        #expect(repo.read("shared.txt", in: worker.worktreePath) == "from the subagent\n")
    }
}
