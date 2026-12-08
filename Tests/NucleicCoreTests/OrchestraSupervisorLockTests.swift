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
@Suite("Orchestra supervisor-held locks", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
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

        let first = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "top", prompt: "edit the top",
                files: [OrchestraFileScope(path: "shared.txt", region: "the header")]),
            parent: supervisor, project: project)
        let second = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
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

    /// A supervisor's turn ends while its workers keep going (the automatic-continuation nudge
    /// starts the next one), so the turn-in-flight guard can't see their writes. Lifecycle release
    /// must fail CLOSED while any worker run task is live — otherwise the files being written
    /// underneath it are handed to another chat.
    @Test func lifecycleReleaseIsRefusedWhileWorkersAreLive() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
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

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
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

    // MARK: - §11.2 The plan carries the scope

    // MARK: - §11.5 Widening a scope mid-run

    /// Knowing a worker's id is not authority over it: only the supervisor that spawned a worker can
    /// re-scope it, and a worker whose run has ended is refused with a pointer at the re-bind lane
    /// (its scope map entry is gone, so a "successful" change would be a silent no-op).
    @Test func scopeChangesAreRefusedForOtherSupervisorsAndSettledWorkers() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let spawn = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "scoped", prompt: "do it",
                files: [OrchestraFileScope(path: "mine.txt")]),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = spawn else {
            Issue.record("expected .spawned, got \(spawn)")
            return
        }

        let stranger = try await store.createSession(in: project, title: "stranger", prompt: "")
        let grant = OrchestraWorkerUpdateRequest(
            workerID: workerID, files: [OrchestraFileScope(path: "other.txt")])
        #expect(
            await store.updateOrchestraWorker(supervisor: stranger, request: grant)
                == .denied(
                    message: "Worker \(workerID.rawValue) was not spawned by this supervisor."))
        // Denied means denied: the stranger's file never entered the scope.
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["other.txt"])
                .resolution == .cancelled)

        // Let the parked worker run to completion; its run task and scope go with it.
        store.releaseOrchestraWorkerSlot()
        await waitFor { !store.hasLiveOrchestraWorkers(supervisorID) }
        let settled = await store.updateOrchestraWorker(supervisor: supervisorID, request: grant)
        guard case .denied(let message) = settled else {
            Issue.record("expected .denied for a worker with no run in flight, got \(settled)")
            return
        }
        #expect(message.contains("no run in flight"))
        #expect(message.contains("nucleic_worker"))  // the lane that does work here

        await store.teardownOrchestra(supervisor: supervisorID)
    }

}
