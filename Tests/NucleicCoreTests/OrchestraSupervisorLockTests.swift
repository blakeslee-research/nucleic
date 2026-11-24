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

    /// Although the supervisor is the holder of record, the initiating worker keeps a persisted,
    /// edit-tagged copy of the lifecycle so its Workers-panel row can name the lock it caused.
    @Test func workerLockLifecycleIsAttributedBackToTheWorker() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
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
        await waitForAsync { !(await store.workerLockEvents(for: workerID)).isEmpty }

        let locks = await store.workerLockEvents(for: workerID)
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

    /// A raw-shell write hydrashell observes after the fact (a redirect the pre-command parse could
    /// not name, such as `{ …; } > file`) is claimed by the supervisor, like every other edit in the
    /// fan-out. Claimed under the worker's own id, it made the worker's next gated edit of that file,
    /// which acquires as the supervisor, queue behind the worker itself.
    @Test func aWorkersObservedShellWriteIsClaimedByTheSupervisor() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "write", prompt: "write it"),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        let worktree = try #require(supervisor.worktreePath)
        let target = (worktree as NSString).appendingPathComponent("Framing.swift")
        await store.observeShellEvents(
            sessionID: workerID,
            calls: [
                MCPApprovalServer.ShellReportCall(
                    kind: .redirect(
                        op: ">", fd: 1, target: target, bytes: 12, truncated: false, hash: "",
                        previewB64: ""),
                    sessionID: workerID.rawValue)
            ])

        let snapshot = await store.lockQueueSnapshot()
        let held = try #require(snapshot.files.first { $0.path == "Framing.swift" })
        // `#require`, not `#expect`: under the old behavior the arbitrate below parks forever.
        try #require(held.holders.map(\.sessionID) == [supervisorID])

        // The worker's next gated edit re-enters the supervisor's lock instead of waiting on itself.
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["Framing.swift"])
                .resolution == .proceed)
        #expect(store.sessionsWaitingForAccess.isEmpty)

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

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "work", prompt: "do it"),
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

    /// No scope means no restriction — a supervisor that dispatched without `files` gets the old
    /// behavior rather than a worker that can't edit anything. Ordinary chats are never checked.
    @Test func workerWithNoScopeIsUnrestrictedAndOrdinaryChatsAreUnaffected() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "unscoped", prompt: "do it"),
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

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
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

    // MARK: - §11.5 Widening a scope mid-run

    /// The round trip §11.3 sends the worker on has to actually end somewhere: the worker is refused,
    /// asks, and the supervisor's reply carries the file. The grant lands BEFORE the worker resumes,
    /// so its retry arbitrates clean — and the reply text restates the complete new scope, since that
    /// is the only channel that can tell the worker what it now holds.
    @Test func replyWithFilesWidensAParkedWorkerBeforeItResumes() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let spawn = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "scoped", prompt: "do it",
                files: [OrchestraFileScope(path: "mine.txt", region: "the parser")]),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = spawn else {
            Issue.record("expected .spawned, got \(spawn)")
            return
        }
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["other.txt"])
                .resolution == .cancelled)

        // Park the worker in `nucleic_ask_supervisor`, exactly as the denial notice tells it to.
        let asked = Task {
            await store.askOrchestraSupervisor(
                worker: workerID, supervisor: supervisorID, question: "may I edit other.txt?")
        }
        _ = await store.superviseOrchestra(supervisor: supervisorID)  // blocks until the question lands

        let reply = await store.replyToOrchestraWorker(
            supervisor: supervisorID,
            request: OrchestraReplyRequest(
                workerID: workerID, reply: "Yes — go ahead.",
                files: [OrchestraFileScope(path: "other.txt", region: "the loader")]))
        guard case .ok(let grantedScope) = reply else {
            Issue.record("expected .ok, got \(reply)")
            return
        }
        // The grant is additive: the worker keeps what it was dispatched with.
        #expect(grantedScope.map(\.path) == ["mine.txt", "other.txt"])

        guard case .answered(let answer) = await asked.value else {
            Issue.record("expected the worker to be answered")
            return
        }
        #expect(answer.contains("Yes — go ahead."))
        #expect(answer.contains("other.txt — the loader"))
        #expect(answer.contains("mine.txt — the parser"))  // the FULL scope, not just the delta

        // The retry that §11.3 refused now goes through, and the original entry still does too.
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["other.txt"])
                .resolution == .proceed)
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["mine.txt"])
                .resolution == .proceed)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// `replace` is the full-reassignment lane: the worker ends up holding exactly what the supervisor
    /// named, so a path it used to own is refused afterwards. That's what makes it usable for handing
    /// a worker off to a different slice of the tree rather than only ever growing its reach.
    @Test func replaceModeReassignsTheScopeInsteadOfGrowingIt() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let spawn = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "scoped", prompt: "do it",
                files: [OrchestraFileScope(path: "mine.txt", region: "the parser")]),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = spawn else {
            Issue.record("expected .spawned, got \(spawn)")
            return
        }

        let update = await store.updateOrchestraWorker(
            supervisor: supervisorID,
            request: OrchestraWorkerUpdateRequest(
                workerID: workerID, files: [OrchestraFileScope(path: "other.txt")],
                scopeMode: .replace))
        guard case .updated(let updatedID, let files, let batch) = update else {
            Issue.record("expected .updated, got \(update)")
            return
        }
        #expect(updatedID == workerID)
        #expect(files.map(\.path) == ["other.txt"])
        #expect(batch == nil)  // no batch named, none moved

        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["other.txt"])
                .resolution == .proceed)
        let refused = await store.arbitrate(
            sessionID: workerID, task: "edit", files: ["mine.txt"])
        #expect(refused.resolution == .cancelled)
        #expect(refused.denialNotice?.contains("other.txt") == true)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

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

    /// Re-planning mid-fan-out: a still-running worker joins another batch, so `nucleic_supervise`
    /// waits on the right set. The batch it left is complete at once (it lost its last runner), and
    /// the persisted placement follows so the Workers panel redraws it under the new heading.
    @Test func batchReassignmentMovesALiveWorkerAndPersistsItsPlacement() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let spawn = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "scan", prompt: "do it", batch: "explore"),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = spawn else {
            Issue.record("expected .spawned, got \(spawn)")
            return
        }

        let update = await store.updateOrchestraWorker(
            supervisor: supervisorID,
            request: OrchestraWorkerUpdateRequest(
                workerID: workerID, batch: "implement", batchPurpose: "land the change"))
        guard case .updated(_, _, let batch) = update else {
            Issue.record("expected .updated, got \(update)")
            return
        }
        #expect(batch == "implement")

        await waitFor {
            store.summaries.first { $0.id == workerID }?.orchestraBatch?.name == "implement"
        }
        let placement = try #require(
            store.summaries.first { $0.id == workerID }?.orchestraBatch)
        #expect(placement.name == "implement")
        #expect(placement.purpose == "land the change")

        // The abandoned batch reads complete rather than parking a supervisor on a group with no
        // members left, and the worker now counts under its new name.
        let explore = await store.superviseOrchestra(supervisor: supervisorID, batch: "explore")
        #expect(explore.awaitedBatchComplete == true)
        #expect(explore.events.isEmpty)
        #expect(explore.batches.first { $0.name == "implement" }?.running == 1)
        #expect(explore.batches.first { $0.name == "explore" }?.running == 0)

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// A sequence step's coordinator batch name IS the chain name `nucleic_supervise {name}` waits
    /// on, so moving one out would strand that wait. The refusal is atomic — the scope in the same
    /// call is not applied either — and says the scope can still be changed on its own.
    @Test func batchReassignmentIsRefusedForASequenceStep() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let (project, supervisorID, supervisor) = try await makeSupervisor(store, repo: repo)

        let dispatch = await store.delegateOrchestraPlan(
            OrchestraPlanRequest(
                plan: "one after another",
                sequences: [
                    OrchestraPlanSequence(
                        name: "migrate",
                        tasks: [
                            OrchestraPlanTask(
                                task: "step one", prompt: "go",
                                files: [OrchestraFileScope(path: "mine.txt")]),
                        ]),
                ]),
            parent: supervisor, project: project)
        guard case .dispatched(let groups) = dispatch,
            let workerID = groups.flatMap(\.workers).first?.workerID
        else {
            Issue.record("expected a dispatched sequence step, got \(dispatch)")
            return
        }

        let refused = await store.updateOrchestraWorker(
            supervisor: supervisorID,
            request: OrchestraWorkerUpdateRequest(
                workerID: workerID, files: [OrchestraFileScope(path: "other.txt")],
                batch: "implement"))
        guard case .denied(let message) = refused else {
            Issue.record("expected .denied for a sequence step, got \(refused)")
            return
        }
        #expect(message.contains("migrate"))
        #expect(message.contains("scope can still be changed"))
        // Atomic: the file that rode along on the refused call was not granted.
        #expect(
            await store.arbitrate(sessionID: workerID, task: "edit", files: ["other.txt"])
                .resolution == .cancelled)

        // The scope alone, with no batch, goes through.
        let allowed = await store.updateOrchestraWorker(
            supervisor: supervisorID,
            request: OrchestraWorkerUpdateRequest(
                workerID: workerID, files: [OrchestraFileScope(path: "other.txt")]))
        guard case .updated(_, let files, _) = allowed else {
            Issue.record("expected .updated, got \(allowed)")
            return
        }
        #expect(files.map(\.path) == ["mine.txt", "other.txt"])

        await store.teardownOrchestra(supervisor: supervisorID)
        store.releaseOrchestraWorkerSlot()
    }

    /// The merge rule itself, without the store: additive by default, keyed on the same normalized
    /// path the lock system compares with, so re-granting a path re-words its region instead of
    /// listing it twice — and `replace` hands back exactly what it was given.
    @Test func mergedScopeUnionsByPathAndPreservesOrder() {
        let existing = [
            OrchestraFileScope(path: "a.txt", region: "the top"),
            OrchestraFileScope(path: "b.txt"),
        ]
        let merged = AppStore.mergedOrchestraScope(
            existing,
            with: [
                OrchestraFileScope(path: "./a.txt", region: "the whole thing"),
                OrchestraFileScope(path: "c.txt"),
            ],
            mode: .add)
        #expect(merged.map(\.path) == ["./a.txt", "b.txt", "c.txt"])  // in place, then appended
        #expect(merged.first?.region == "the whole thing")  // re-worded, not duplicated

        let replaced = AppStore.mergedOrchestraScope(
            existing, with: [OrchestraFileScope(path: "c.txt")], mode: .replace)
        #expect(replaced.map(\.path) == ["c.txt"])
        // `replace` with nothing makes the worker unscoped — the same meaning an empty scope has
        // everywhere else — rather than freezing it out of every file.
        #expect(AppStore.mergedOrchestraScope(existing, with: [], mode: .replace).isEmpty)
        // An empty additive grant is a no-op, not an erasure.
        #expect(
            AppStore.mergedOrchestraScope(existing, with: [], mode: .add).map(\.path)
                == ["a.txt", "b.txt"])
    }
}
