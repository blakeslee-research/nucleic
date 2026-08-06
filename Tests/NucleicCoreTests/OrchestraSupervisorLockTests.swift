import Foundation
import Testing

@testable import NucleicCore

/// LOCKING §11 — an Orchestra fan-out locks as ONE session (the supervisor), and the separation
/// between its workers comes from the plan's per-task file scopes rather than from the lock queue.
///
/// Every test here parks the workers before they can run: the concurrency cap is set to 1 and the
/// only slot is taken, so each spawned worker sits in `acquireOrchestraWorkerSlot` with its scope
/// recorded and its run task registered. That's the state the assertions are about (a live worker
/// mid-fan-out), and it keeps them deterministic — a worker allowed to run would finish instantly
/// against a scripted backend and clear its own scope.
@MainActor
@Suite("Orchestra supervisor-held locks", .serialized, .isolatedContainerSettings)
struct OrchestraSupervisorLockTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
    }

    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    private func waitForAsync(
        _ condition: @escaping () async -> Bool, timeoutMs: Int = 3000
    ) async {
        var elapsed = 0
        while !(await condition()) && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    /// A Control project, an Orchestra supervisor chat in it, and the one worker slot already
    /// taken — so every worker spawned afterwards parks instead of running.
    private func makeSupervisor(_ store: AppStore, repo: GitTestRepo) async throws
        -> (project: Project, id: SessionID, session: Session)
    {
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        store.defaultOrchestraMaxConcurrentWorkers = 1
        #expect(await store.acquireOrchestraWorkerSlot())  // occupy it; workers queue behind
        let id = try await store.createSession(
            in: project, title: "supervisor", prompt: "",
            effort: OrchestrationMode.effortSentinel)
        let session = try #require(await store.liveSnapshot(id)).session
        let summary = try #require(store.summaries.first { $0.id == id })
        #expect(store.orchestraActive(summary))  // the precondition for supervisor-held locks
        return (project, id, session)
    }

    // MARK: - §11.1 The supervisor is the holder of record

    /// The point of the change: two workers the supervisor sent at the SAME file both proceed,
    /// because the lock is recorded against the supervisor and re-granted to it. An unrelated chat
    /// in the same domain still queues behind that one holder — the fan-out looks like a single
    /// editor from the outside, which is what it is.
    @Test func siblingWorkersEditOneFileWhileOutsidersStillQueue() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let first = await store.spawnOrchestraSubagent(
            OrchestraSubagentRequest(
                task: "top", prompt: "edit the top",
                files: [OrchestraFileScope(path: "shared.txt", region: "the header")]),
            parent: supervisor, project: project)
        let second = await store.spawnOrchestraSubagent(
            OrchestraSubagentRequest(
                task: "bottom", prompt: "edit the bottom",
                files: [OrchestraFileScope(path: "shared.txt", region: "the footer")]),
            parent: supervisor, project: project)
        guard case .spawned(let workerA, _, _) = first, case .spawned(let workerB, _, _) = second
        else {
            Issue.record("expected two spawned workers, got \(first) / \(second)")
            return
        }

        // Both workers edit the same file, at the same time, with no queue between them.
        #expect(
            await store.arbitrate(sessionID: workerA, task: "edit", files: ["shared.txt"])
                .resolution == .proceed)
        #expect(
            await store.arbitrate(sessionID: workerB, task: "edit", files: ["shared.txt"])
                .resolution == .proceed)
        #expect(store.sessionsWaitingForAccess.isEmpty)

        // The lock is the SUPERVISOR's — neither worker appears as a holder.
        let snapshot = await store.lockQueueSnapshot()
        let held = try #require(snapshot.files.first { $0.path == "shared.txt" })
        #expect(held.holders.map(\.sessionID) == [supervisorID])

        // An outside chat in the same domain contends exactly as it did before.
        let outsiderID = try await store.createSession(in: project, title: "outsider", prompt: "")
        let outside = Task { await store.arbitrate(sessionID: outsiderID, task: "edit", files: ["shared.txt"]) }
        await waitFor { store.sessionsWaitingForAccess.contains(outsiderID) }
        #expect(store.sessionsWaitingForAccess.contains(outsiderID))
        #expect(store.lockWaits[outsiderID]?.holders.map(\.sessionID) == [supervisorID])
        outside.cancel()

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// Although the supervisor is the holder of record, the initiating worker keeps a persisted,
    /// edit-tagged copy of the lifecycle so its Subagents-panel row can name the lock it caused.
    @Test func workerLockLifecycleIsAttributedBackToTheWorker() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraSubagent(
            OrchestraSubagentRequest(
                task: "edit", prompt: "edit it",
                files: [OrchestraFileScope(path: "Worker.swift")]),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }

        #expect(await store.arbitrate(
            sessionID: workerID, task: "edit", files: ["Worker.swift"],
            toolUseID: "worker-edit").resolution == .proceed)
        await waitForAsync { !(await store.subagentLockEvents(for: workerID)).isEmpty }

        let locks = await store.subagentLockEvents(for: workerID)
        #expect(locks == [NoteLock(state: .acquired, paths: ["Worker.swift"])])
        let snapshot = try #require(await store.snapshot(workerID, sinceSeq: 0))
        let attributed = snapshot.recentEvents.compactMap { event -> NoteEvent? in
            guard case .note(let note) = event.kind, note.lock != nil else { return nil }
            return note
        }
        #expect(attributed.last?.toolCallID == "worker-edit")

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// A worker runs in its supervisor's checkout and cuts nothing of its own — the condition that
    /// makes supervisor-held locks sound (release is measured in the holder's tree) and that makes
    /// "two workers in one file" mean one file rather than two copies. Its `baseSHA` stays `nil`,
    /// which is also what keeps every worktree-removing path off the borrowed checkout.
    @Test func spawnedWorkerInheritsTheSupervisorsWorktree() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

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
        #expect(worker.parentRef == supervisor.parentRef)
        #expect(worker.rootRef == supervisor.rootRef)
        #expect(worker.baseSHA == nil)  // no fork point of its own — the supervisor owns the branch
        // And no second worktree was cut for it.
        let worktreesDir = (repo.root as NSString).appendingPathComponent(".nucleic/worktrees")
        let cut = (try? FileManager.default.contentsOfDirectory(atPath: worktreesDir)) ?? []
        #expect(cut.count == 1)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// A supervisor's turn ends while its workers keep going (the automatic-continuation nudge
    /// starts the next one), so the turn-in-flight guard can't see their writes. Lifecycle release
    /// must fail CLOSED while any worker run task is live — otherwise the files being written
    /// underneath it are handed to another chat.
    @Test func lifecycleReleaseIsRefusedWhileWorkersAreLive() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraSubagent(
            OrchestraSubagentRequest(
                task: "work", prompt: "do it",
                files: [OrchestraFileScope(path: "shared.txt")]),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["shared.txt"])
                .resolution == .proceed)
        #expect(store.hasLiveOrchestraWorkers(supervisorID))

        // The supervisor is idle between turns; the release path must still decline.
        await store.releaseCompletedSessionLocks(supervisorID)
        let stillHeld = await store.lockQueueSnapshot()
        #expect(stillHeld.files.contains { $0.path == "shared.txt" })

        // Once the fan-out is over, the guard lifts (the lock then follows the ordinary rules).
        await store.teardownOrchestra(supervisor: supervisorID)
        await waitFor { !store.hasLiveOrchestraWorkers(supervisorID) }
        #expect(!store.hasLiveOrchestraWorkers(supervisorID))
        store.releaseOrchestraWorkerSlot()
    }

    // MARK: - §11.3 Scope enforcement at the edit gate

    /// Since the lock manager no longer separates siblings, the assigned `files` do. An edit to a
    /// path outside the scope is refused with a notice that names what was out of scope, restates
    /// the assignment, and points at `nucleic_ask_supervisor` — not the generic "another agent
    /// holds this", which would send the worker hunting for a conflict that doesn't exist.
    @Test func editOutsideTheAssignedScopeIsRefusedWithTheScopeNotice() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraSubagent(
            OrchestraSubagentRequest(
                task: "scoped", prompt: "do it",
                files: [OrchestraFileScope(path: "Sources/mine.swift", region: "the parser")]),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }

        let refused = await store.arbitrate(
            sessionID: workerID, task: "edit", files: ["Sources/theirs.swift"])
        #expect(refused.resolution == .cancelled)
        let notice = try #require(refused.denialNotice)
        #expect(notice.contains("theirs.swift"))
        #expect(notice.contains("Sources/mine.swift"))
        #expect(notice.contains("the parser"))
        #expect(notice.contains("nucleic_ask_supervisor"))
        // Refused BEFORE the lock manager saw it: nothing was acquired for the out-of-scope path.
        let snapshot = await store.lockQueueSnapshot()
        #expect(!snapshot.files.contains { $0.path == "Sources/theirs.swift" })

        // The assigned file still goes through.
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["Sources/mine.swift"])
                .resolution == .proceed)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// No scope means no restriction — a supervisor that dispatched without `files` gets the old
    /// behavior rather than a worker that can't edit anything. Ordinary chats are never checked.
    @Test func workerWithNoScopeIsUnrestrictedAndOrdinaryChatsAreUnaffected() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraSubagent(
            OrchestraSubagentRequest(task: "unscoped", prompt: "do it"),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        let anywhere = await store.arbitrate(
            sessionID: workerID, task: "edit", files: ["anything/at/all.txt"])
        #expect(anywhere.resolution == .proceed)
        #expect(anywhere.denialNotice == nil)

        let plainID = try await store.createSession(in: project, title: "plain", prompt: "")
        let plain = await store.arbitrate(sessionID: plainID, task: "edit", files: ["elsewhere.txt"])
        #expect(plain.resolution == .proceed)
        #expect(plain.denialNotice == nil)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// A directory scope covers the files under it — the same overlap rule the lock system uses
    /// everywhere else (`ConflictDetector.pathsOverlap`), not string equality.
    @Test func aDirectoryScopeCoversFilesBeneathIt() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraSubagent(
            OrchestraSubagentRequest(
                task: "docs", prompt: "do it",
                files: [OrchestraFileScope(path: "docs", region: "everything in here")]),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["docs/LOCKING.md"])
                .resolution == .proceed)
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["Sources/x.swift"])
                .resolution == .cancelled)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    // MARK: - §11.2 The plan carries the scope

    /// The scope has to survive the whole path from the supervisor's plan to the worker's edit
    /// gate: `nucleic_delegate_plan` → `OrchestraPlanTask.files` → the spawn → enforcement. Per
    /// task, not per plan — each worker gets its own slice of the same file.
    @Test func delegatedPlanCarriesEachTasksScopeToItsWorker() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.delegateOrchestraPlan(
            OrchestraPlanRequest(
                plan: "split the file",
                batches: [
                    OrchestraPlanBatch(
                        name: "implement",
                        tasks: [
                            OrchestraPlanTask(
                                task: "header", prompt: "write the header",
                                files: [OrchestraFileScope(path: "app.css", region: "the header rules")]),
                            OrchestraPlanTask(
                                task: "footer", prompt: "write the footer",
                                files: [OrchestraFileScope(path: "app.css", region: "the footer rules")]),
                            OrchestraPlanTask(
                                task: "readme", prompt: "document it",
                                files: [OrchestraFileScope(path: "README.md")]),
                        ]),
                ]),
            parent: supervisor, project: project)
        guard case .dispatched(let batches) = result else {
            Issue.record("expected .dispatched, got \(result)")
            return
        }
        let workers = batches.flatMap(\.workers)
        #expect(workers.count == 3)
        let header = try #require(workers.first { $0.task == "header" }).workerID
        let footer = try #require(workers.first { $0.task == "footer" }).workerID
        let readme = try #require(workers.first { $0.task == "readme" }).workerID

        // The two css workers share the file; the readme worker is kept out of it.
        #expect(
            await store.arbitrate(sessionID: header, task: "edit", files: ["app.css"])
                .resolution == .proceed)
        #expect(
            await store.arbitrate(sessionID: footer, task: "edit", files: ["app.css"])
                .resolution == .proceed)
        let refused = await store.arbitrate(sessionID: readme, task: "edit", files: ["app.css"])
        #expect(refused.resolution == .cancelled)
        #expect(refused.denialNotice?.contains("README.md") == true)
        #expect(
            await store.arbitrate(sessionID: readme, task: "edit", files: ["README.md"])
                .resolution == .proceed)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// The worker can't be enforced against a scope it was never told about, so the assignment is
    /// prepended to its opening prompt — including the per-file region, which is the only statement
    /// of the split that keeps two workers in one file off each other's lines.
    @Test func theScopeIsBriefedIntoTheWorkersOpeningPrompt() async throws {
        let briefing = AppStore.orchestraScopeBriefing([
            OrchestraFileScope(path: "app.css", region: "the header rules"),
            OrchestraFileScope(path: "README.md"),
        ])
        #expect(briefing.contains("app.css — the header rules"))
        #expect(briefing.contains("README.md — the whole file"))
        #expect(briefing.contains("nucleic_ask_supervisor"))
        // No scope, no paragraph — an unscoped worker's prompt is untouched.
        #expect(AppStore.orchestraScopeBriefing([]).isEmpty)
    }
}
