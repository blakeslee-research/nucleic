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
                files: [OrchestraFileScope(path: "shared.txt", region: "the header", shared: true)]),
            parent: supervisor, project: project)
        let second = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "bottom", prompt: "edit the bottom",
                files: [OrchestraFileScope(path: "shared.txt", region: "the footer", shared: true)]),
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

    // MARK: - §11.8 The write-scope ledger

    private func ledgerWorkers(_ store: AppStore, _ supervisorID: SessionID) async -> [JSONValue] {
        let result = await store.orchestraLedgerAction(
            supervisor: supervisorID, request: OrchestraLedgerRequest(action: .list))
        guard case .ok(let payload) = result else { return [] }
        return payload["workers"]?.arrayValue ?? []
    }

    private func spawnedID(_ result: OrchestraWorkerResult) -> SessionID? {
        if case .spawned(let id, _, _) = result { return id }
        return nil
    }

    /// The point of the ledger: handing a second worker a file the first already owns is refused
    /// with the owner named, BEFORE any session is created for it — a refusal must not leave a
    /// worker behind.
    @Test func overlappingClaimIsRefusedBeforeAnyWorkerIsCreated() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let first = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "parser work", prompt: "edit it",
                files: [OrchestraFileScope(path: "Sources/Parser.swift", region: "the lexer")]),
            parent: supervisor, project: project)
        let workerA = try #require(spawnedID(first))

        let sessionsBefore = store.summaries.count
        let second = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "also parser", prompt: "edit it too",
                files: [OrchestraFileScope(path: "Sources/Parser.swift", region: "the parser")]),
            parent: supervisor, project: project)
        guard case .denied(let message) = second else {
            Issue.record("expected the overlapping claim to be refused, got \(second)")
            return
        }
        #expect(message.contains(workerA.rawValue))
        #expect(message.contains("parser work"))
        #expect(message.contains("shared"))  // the explicit opt-in is named as a way forward
        #expect(store.summaries.count == sessionsBefore)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// A task with neither `files` nor `read_only` is the old "unrestricted worker" by omission.
    @Test func dispatchWithNeitherFilesNorReadOnlyIsRefused() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let bare = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "vague", prompt: "do things"),
            parent: supervisor, project: project)
        guard case .denied(let message) = bare else {
            Issue.record("expected a refusal, got \(bare)")
            return
        }
        #expect(message.contains("read_only"))
        #expect(message.contains("files"))

        // The two declarations contradict each other.
        let both = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "confused", prompt: "x",
                files: [OrchestraFileScope(path: "a.txt")], readOnly: true),
            parent: supervisor, project: project)
        guard case .denied = both else {
            Issue.record("expected files + read_only to be refused, got \(both)")
            return
        }
        // `shared` without a `region` names no part of the file.
        let unregioned = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "shy", prompt: "x",
                files: [OrchestraFileScope(path: "a.txt", shared: true)]),
            parent: supervisor, project: project)
        guard case .denied = unregioned else {
            Issue.record("expected shared without a region to be refused, got \(unregioned)")
            return
        }

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// A read-only worker holds a ledger row with nothing claimed, and every write it attempts is
    /// refused at the edit gate with a notice that says so — it is not left unrestricted.
    @Test func readOnlyWorkerIsRefusedEveryWrite() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "explore", prompt: "look around", readOnly: true),
            parent: supervisor, project: project)
        let workerID = try #require(spawnedID(result))

        let refused = await store.arbitrate(
            sessionID: workerID, task: "edit", files: ["Sources/anything.swift"])
        #expect(refused.resolution == .cancelled)
        let notice = try #require(refused.denialNotice)
        #expect(notice.contains("read-only"))
        #expect(notice.contains("nucleic_ask_supervisor"))

        let rows = await ledgerWorkers(store, supervisorID)
        #expect(rows.first?["read_only"] == .bool(true))

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// The supervisor takes the REAL lock for a claim before its worker starts — not on the
    /// worker's first edit — and the table says so. The worker here is still parked for a slot, so
    /// it has made no edit at all.
    @Test func claimsAreLockedForTheSupervisorBeforeTheWorkerStarts() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "owner", prompt: "edit",
                files: [OrchestraFileScope(path: "owned.txt", region: "all of it")]),
            parent: supervisor, project: project)
        let workerID = try #require(spawnedID(result))

        await waitForAsync {
            await self.ledgerWorkers(store, supervisorID).first?["claims"]?.arrayValue?.first?["lock"]?
                .stringValue == "held by this chat"
        }
        let rows = await ledgerWorkers(store, supervisorID)
        let row = try #require(rows.first)
        #expect(row["worker_id"]?.stringValue == workerID.rawValue)
        #expect(row["task"]?.stringValue == "owner")
        let claim = try #require(row["claims"]?.arrayValue?.first)
        #expect(claim["path"]?.stringValue == "owned.txt")
        #expect(claim["region"]?.stringValue == "all of it")
        #expect(claim["lock"]?.stringValue == "held by this chat")

        // The lock manager agrees: the holder is the supervisor, not the worker.
        let snapshot = await store.lockQueueSnapshot()
        let held = try #require(snapshot.files.first { $0.path == "owned.txt" })
        #expect(held.holders.map(\.sessionID) == [supervisorID])

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// A claimed file another chat is editing parks the WORKER in the lock queue — visibly, with the
    /// blocker named — rather than letting it start and stall on its first edit. The supervisor's
    /// dispatch call has already returned by then.
    @Test func claimOnAFileAnOutsideChatHoldsParksTheWorkerInTheLockQueue() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let outsiderID = try await store.createSession(in: project, title: "outsider", prompt: "")
        #expect(
            await store.arbitrate(sessionID: outsiderID, task: "edit", files: ["busy.txt"])
                .resolution == .proceed)

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "wants busy", prompt: "edit",
                files: [OrchestraFileScope(path: "busy.txt")]),
            parent: supervisor, project: project)
        let workerID = try #require(spawnedID(result))  // returned at once; did not wait

        await waitFor { store.sessionsWaitingForAccess.contains(workerID) }
        #expect(store.sessionsWaitingForAccess.contains(workerID))

        let rows = await ledgerWorkers(store, supervisorID)
        let row = try #require(rows.first)
        #expect(row["state"]?.stringValue == "waiting for a file lock")
        let lock = try #require(row["claims"]?.arrayValue?.first?["lock"]?.stringValue)
        #expect(lock.contains("blocked"))
        #expect(lock.contains("outsider"))

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// `check` is the dry run, `transfer` moves a claim between workers in one step, and `release`
    /// frees one — each visible to the very next dispatch.
    @Test func checkTransferAndReleaseMaintainTheTable() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let first = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "giver", prompt: "x", files: [OrchestraFileScope(path: "a.txt")]),
            parent: supervisor, project: project)
        let second = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "taker", prompt: "x", files: [OrchestraFileScope(path: "b.txt")]),
            parent: supervisor, project: project)
        let giver = try #require(spawnedID(first))
        let taker = try #require(spawnedID(second))

        // check: a.txt is owned (by the giver), c.txt is free.
        let checked = await store.orchestraLedgerAction(
            supervisor: supervisorID,
            request: OrchestraLedgerRequest(action: .check, paths: ["a.txt", "c.txt"]))
        guard case .ok(let payload) = checked, let rows = payload["paths"]?.arrayValue else {
            Issue.record("expected a check result, got \(checked)")
            return
        }
        #expect(rows[0]["free"] == .bool(false))
        #expect(rows[0]["owners"]?.arrayValue?.first?["worker_id"]?.stringValue == giver.rawValue)
        #expect(rows[1]["free"] == .bool(true))

        // transfer: a.txt moves to the taker; the giver can no longer write it, the taker can.
        let moved = await store.orchestraLedgerAction(
            supervisor: supervisorID,
            request: OrchestraLedgerRequest(
                action: .transfer, workerID: giver, toWorkerID: taker, paths: ["a.txt"]))
        guard case .ok = moved else {
            Issue.record("expected the transfer to succeed, got \(moved)")
            return
        }
        #expect(
            await store.arbitrate(sessionID: giver, task: "edit", files: ["a.txt"]).resolution
                == .cancelled)
        #expect(
            await store.arbitrate(sessionID: taker, task: "edit", files: ["a.txt"]).resolution
                == .proceed)

        // A new dispatch for a.txt now names the TAKER as the owner.
        let blocked = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "third", prompt: "x", files: [OrchestraFileScope(path: "a.txt")]),
            parent: supervisor, project: project)
        guard case .denied(let message) = blocked else {
            Issue.record("expected a refusal naming the taker, got \(blocked)")
            return
        }
        #expect(message.contains(taker.rawValue))

        // release: free it from the taker, and the same dispatch is accepted.
        let released = await store.orchestraLedgerAction(
            supervisor: supervisorID,
            request: OrchestraLedgerRequest(action: .release, workerID: taker, paths: ["a.txt"]))
        guard case .ok = released else {
            Issue.record("expected the release to succeed, got \(released)")
            return
        }
        let retry = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "third", prompt: "x", files: [OrchestraFileScope(path: "a.txt")]),
            parent: supervisor, project: project)
        #expect(spawnedID(retry) != nil)

        // Maintenance is the owner supervisor's alone.
        let stranger = try await store.createSession(in: project, title: "stranger", prompt: "")
        let theft = await store.orchestraLedgerAction(
            supervisor: stranger,
            request: OrchestraLedgerRequest(action: .release, workerID: taker, paths: ["b.txt"]))
        guard case .denied = theft else {
            Issue.record("another chat must not edit this supervisor's table, got \(theft)")
            return
        }

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// "Yes, also take that file" is an assignment like any other: it must not hand a worker a file
    /// another running worker owns.
    @Test func grantOverlappingAnotherWorkersClaimIsRefused() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let first = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "owner", prompt: "x", files: [OrchestraFileScope(path: "mine.txt")]),
            parent: supervisor, project: project)
        let second = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "other", prompt: "x", files: [OrchestraFileScope(path: "theirs.txt")]),
            parent: supervisor, project: project)
        let owner = try #require(spawnedID(first))
        let other = try #require(spawnedID(second))

        let refused = await store.updateOrchestraWorker(
            supervisor: supervisorID,
            request: OrchestraWorkerUpdateRequest(
                workerID: other, files: [OrchestraFileScope(path: "mine.txt")]))
        guard case .denied(let message) = refused else {
            Issue.record("expected the grant to be refused, got \(refused)")
            return
        }
        #expect(message.contains(owner.rawValue))
        // Refused means unchanged: the other worker still cannot write the file.
        #expect(
            await store.arbitrate(sessionID: other, task: "edit", files: ["mine.txt"]).resolution
                == .cancelled)

        // A grant of a free file goes through and shows up in the table.
        let granted = await store.updateOrchestraWorker(
            supervisor: supervisorID,
            request: OrchestraWorkerUpdateRequest(
                workerID: other, files: [OrchestraFileScope(path: "extra.txt")]))
        guard case .updated(_, let scope, _) = granted else {
            Issue.record("expected the free grant to succeed, got \(granted)")
            return
        }
        #expect(scope.map(\.path) == ["theirs.txt", "extra.txt"])

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// Steps of one sequence run strictly one after another, so a later step refining an earlier
    /// step's file is ordinary and must not be refused as a double assignment. Tasks of one BATCH
    /// run side by side, so the same overlap there is refused (and only that task is rejected).
    @Test func sequenceStepsMayShareAFileButBatchTasksMayNot() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let chain = await store.delegateOrchestraPlan(
            OrchestraPlanRequest(
                plan: "implement, then test",
                sequences: [
                    OrchestraPlanSequence(
                        name: "chain",
                        tasks: [
                            OrchestraPlanTask(
                                task: "step one", prompt: "implement",
                                files: [OrchestraFileScope(path: "feature.swift", region: "impl")]),
                            OrchestraPlanTask(
                                task: "step two", prompt: "refine",
                                files: [OrchestraFileScope(path: "feature.swift", region: "docs")]),
                        ])
                ]),
            parent: supervisor, project: project)
        guard case .dispatched(let chained) = chain else {
            Issue.record("expected the sequence to dispatch, got \(chain)")
            return
        }
        #expect(chained.first?.rejected.isEmpty == true)
        #expect(chained.first?.workers.count == 2)

        let batch = await store.delegateOrchestraPlan(
            OrchestraPlanRequest(
                plan: "two at once",
                batches: [
                    OrchestraPlanBatch(
                        name: "side by side",
                        tasks: [
                            OrchestraPlanTask(
                                task: "left", prompt: "x",
                                files: [OrchestraFileScope(path: "wide.swift", region: "top")]),
                            OrchestraPlanTask(
                                task: "right", prompt: "x",
                                files: [OrchestraFileScope(path: "wide.swift", region: "bottom")]),
                        ])
                ]),
            parent: supervisor, project: project)
        guard case .dispatched(let batches) = batch else {
            Issue.record("expected the batch to dispatch its first task, got \(batch)")
            return
        }
        #expect(batches.first?.workers.map(\.task) == ["left"])
        #expect(batches.first?.rejected.map(\.task) == ["right"])

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// The fan-out ends with the supervisor's turn, so its claims do: a prepared sequence step whose
    /// run never started has no `defer` of its own, and a stale claim would refuse those files to
    /// every later assignment.
    @Test func teardownClearsTheLedger() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "owner", prompt: "x", files: [OrchestraFileScope(path: "mine.txt")]),
            parent: supervisor, project: project)
        #expect(spawnedID(result) != nil)
        #expect(await ledgerWorkers(store, supervisorID).count == 1)

        await store.teardownOrchestra(supervisor: supervisorID)
        #expect(await ledgerWorkers(store, supervisorID).isEmpty)
        store.releaseOrchestraWorkerSlot()
    }

}
