import Foundation
import Testing

@testable import NucleicCore

/// Holds a scripted turn open until the test releases it, so a worker's row is still mid-run when
/// the "next launch" reads the database — what an unclean exit actually leaves behind.
private actor RecoveryGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

/// An Orchestra worker's whole lifecycle — its run task, its coordinator, the queued-worker set —
/// lives in memory and dies with the process. These tests cover what a relaunch does with the rows
/// it left behind: settle them terminal (so no surface claims a run nobody is driving), and hand
/// them back to the supervisor agent, which is the only party that can act on them. The user
/// deliberately cannot: a worker chat has no composer and no controls.
@MainActor
@Suite("Orchestra restart recovery", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct OrchestraRestartRecoveryTests {
    private let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }

    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 5_000) async {
        var elapsed = 0
        while !condition(), elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    private func worker(
        status: SessionStatus, disposition: TurnDisposition?, lastSeq: UInt64 = 4,
        spawnedBy: SessionID? = .generate()
    ) -> Session {
        Session(
            id: .generate(), projectID: .generate(), backend: .claudeCode, title: "worker",
            status: status, spawnedBySessionID: spawnedBy, rootSpawnedBySessionID: spawnedBy,
            lastSeq: lastSeq, transcriptPath: "/tmp/none.jsonl",
            lastTurnDisposition: disposition, createdAt: now(), updatedAt: now())
    }

    /// Every shape an abandoned worker takes is equally unreachable, so all of them settle the same
    /// way — including one a pre-fix launch already flattened to a bare `.awaitingInput`, which this
    /// predicate migrates on sight. Only a worker that genuinely reported is left alone.
    @Test func everyAbandonedWorkerShapeIsClassifiedOrphaned() {
        // Prepared but never started, and killed mid-turn: both persist `.running`.
        #expect(AppStore.isOrphanedOrchestraWorker(
            worker(status: .running, disposition: nil, lastSeq: 0)))
        #expect(AppStore.isOrphanedOrchestraWorker(worker(status: .running, disposition: nil)))
        // Parked on a `nucleic_monitor` watch that died with the process.
        #expect(AppStore.isOrphanedOrchestraWorker(
            worker(status: .awaitingInput, disposition: .waitingBackground)))
        // Wrecked by a launch that predates this fix — the migration.
        #expect(AppStore.isOrphanedOrchestraWorker(
            worker(status: .awaitingInput, disposition: nil)))
        // Blocked on an approval nothing will now answer.
        #expect(AppStore.isOrphanedOrchestraWorker(
            worker(status: .awaitingApproval, disposition: nil)))

        // Reported cleanly: its result stands, and its supervisor may still re-bind it.
        #expect(!AppStore.isOrphanedOrchestraWorker(
            worker(status: .awaitingInput, disposition: .completed)))
        #expect(!AppStore.isOrphanedOrchestraWorker(
            worker(status: .finished, disposition: nil)))
        // Already settled by an earlier launch — terminal, so recovery never repeats.
        #expect(!AppStore.isOrphanedOrchestraWorker(
            worker(status: .interrupted, disposition: nil)))
        // Not a worker at all: an ordinary chat keeps the resumable `.awaitingInput` treatment.
        #expect(!AppStore.isOrphanedOrchestraWorker(
            worker(status: .running, disposition: nil, spawnedBy: nil)))
    }

    /// End to end across a simulated crash: the worker row settles Failed instead of impersonating
    /// a finished run, its supervisor's row raises no "Worker Needs You" the user could never
    /// clear, and the supervisor's *agent* is handed the facts in a silent steering turn.
    @Test func relaunchSettlesTheWorkerAndBriefsItsSupervisor() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcripts = URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts")
        // Holds the worker's turn open for the lifetime of the test, so its row is still `.running`
        // when the "next launch" reads the database — exactly what an unclean exit leaves behind.
        let workerTurn = RecoveryGate()
        defer { Task { await workerTurn.open() } }

        let supervisorID: SessionID
        let workerID: SessionID
        do {
            let store = AppStore(
                database: try GRDBMetadataStore(path: dbPath),
                worktrees: GitWorktreeManager(now: now), transcriptsDir: transcripts, now: now,
                backendFactory: { session in
                    ScriptedBackend(now: now) { emitter, _ in
                        emitter.emit(.sessionStarted(SessionStarted(
                            backendSessionID: "be-\(session.id.rawValue)", model: "worker-model",
                            cwd: session.worktreePath ?? "", toolNames: [])))
                        if session.spawnedBySessionID != nil { await workerTurn.wait() }
                        emitter.emit(.turnCompleted(
                            TurnCompleted(stopReason: "end_turn", usage: nil)))
                        emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                    }
                })
            let project = try #require(await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main"))
            supervisorID = try await store.createSession(
                in: project, title: "supervisor", prompt: "plan",
                effort: OrchestrationMode.effortSentinel)
            await waitFor {
                store.summaries.first { $0.id == supervisorID }?.status == .awaitingInput
            }
            let supervisor = try #require(await store.liveSnapshot(supervisorID)).session
            let spawned = await store.spawnOrchestraWorker(
                OrchestraWorkerRequest(task: "audit the parser", prompt: "find the bugs"),
                parent: supervisor, project: project)
            guard case .spawned(let id, _, _) = spawned else {
                Issue.record("expected a worker spawn, got \(spawned)")
                return
            }
            workerID = id
            await waitFor { store.summaries.first { $0.id == workerID }?.status == .running }
        }

        // --- the next launch ---
        let backends = LockedBox<[SessionID: ScriptedBackend]>([:])
        let relaunched = AppStore(
            database: try GRDBMetadataStore(path: dbPath),
            worktrees: GitWorktreeManager(now: now), transcriptsDir: transcripts, now: now,
            backendFactory: { session in
                let backend = ScriptedBackend(now: now) { emitter, _ in
                    emitter.emit(.sessionStarted(SessionStarted(
                        backendSessionID: "be-\(session.id.rawValue)", model: "m",
                        cwd: session.worktreePath ?? "", toolNames: [])))
                    emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                    emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                }
                var values = backends.get()
                values[session.id] = backend
                backends.set(values)
                return backend
            })
        await relaunched.loadProjects()
        await relaunched.loadSessions()

        // The worker settles terminal: "Failed" everywhere, rather than "Awaiting input" in its
        // header and "Done" in the Workers panel for a run that never happened.
        let recovered = try #require(relaunched.summaries.first { $0.id == workerID })
        #expect(recovered.status == .interrupted)
        #expect(recovered.disposition == nil)
        // …and the supervisor's row stays quiet: there was never anything the user could answer.
        let supervisorRow = try #require(relaunched.summaries.first { $0.id == supervisorID })
        #expect(supervisorRow.workerAttentionCount == 0)
        #expect(supervisorRow.workerApprovalCount == 0)
        #expect(supervisorRow.statusLabel != "Subagent Needs You")

        // The supervisor's agent is told, in a turn the user did not type.
        await waitFor { backends.get()[supervisorID]?.lastResume != nil }
        let brief = try #require(backends.get()[supervisorID]?.lastResume?.prompt?.plainText)
        #expect(brief.contains("[Nucleic] Restart recovery"))
        #expect(brief.contains(workerID.rawValue))
        #expect(brief.contains("audit the parser"))  // the exact label a re-bind must repeat
        #expect(brief.contains("nucleic_worker"))
        #expect(brief.contains("archive_subsession"))

        // The injected turn is not echoed as a user message, but the restart is still auditable.
        let events = try #require(
            await relaunched.transcriptEvents(supervisorID, afterSeq: 0)?.events)
        #expect(events.contains { event in
            if case .note(let note) = event.kind { return note.text.contains("Restart recovery") }
            return false
        })
        #expect(!events.contains { event in
            if case .userText(let text) = event.kind {
                return text.text.contains("Restart recovery")
            }
            return false
        })
    }

    /// `.interrupted` is terminal, so the *next* launch classifies nothing and briefs nobody. The
    /// state transition is the guard — there is no "already recovered" flag to persist, and a
    /// supervisor is never woken twice for the same abandoned worker.
    @Test func secondRelaunchBriefsNobody() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcripts = URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts")
        let workerTurn = RecoveryGate()
        defer { Task { await workerTurn.open() } }

        let supervisorID: SessionID
        let workerID: SessionID
        do {
            let store = AppStore(
                database: try GRDBMetadataStore(path: dbPath),
                worktrees: GitWorktreeManager(now: now), transcriptsDir: transcripts, now: now,
                backendFactory: { session in
                    ScriptedBackend(now: now) { emitter, _ in
                        emitter.emit(.sessionStarted(SessionStarted(
                            backendSessionID: "be-\(session.id.rawValue)", model: "worker-model",
                            cwd: session.worktreePath ?? "", toolNames: [])))
                        if session.spawnedBySessionID != nil { await workerTurn.wait() }
                        emitter.emit(.turnCompleted(
                            TurnCompleted(stopReason: "end_turn", usage: nil)))
                        emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                    }
                })
            let project = try #require(await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main"))
            supervisorID = try await store.createSession(
                in: project, title: "supervisor", prompt: "plan",
                effort: OrchestrationMode.effortSentinel)
            await waitFor {
                store.summaries.first { $0.id == supervisorID }?.status == .awaitingInput
            }
            let supervisor = try #require(await store.liveSnapshot(supervisorID)).session
            let spawned = await store.spawnOrchestraWorker(
                OrchestraWorkerRequest(task: "audit the parser", prompt: "find the bugs"),
                parent: supervisor, project: project)
            guard case .spawned(let id, _, _) = spawned else {
                Issue.record("expected a worker spawn, got \(spawned)")
                return
            }
            workerID = id
            await waitFor { store.summaries.first { $0.id == workerID }?.status == .running }
        }

        do {  // first relaunch: settles the worker and briefs the supervisor
            let first = AppStore(
                database: try GRDBMetadataStore(path: dbPath),
                worktrees: GitWorktreeManager(now: now), transcriptsDir: transcripts, now: now,
                backendFactory: { session in
                    ScriptedBackend(now: now) { emitter, _ in
                        emitter.emit(.sessionStarted(SessionStarted(
                            backendSessionID: "be-\(session.id.rawValue)", model: "m",
                            cwd: session.worktreePath ?? "", toolNames: [])))
                        emitter.emit(.turnCompleted(
                            TurnCompleted(stopReason: "end_turn", usage: nil)))
                        emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                    }
                })
            await first.loadProjects()
            await first.loadSessions()
            await waitFor { first.summaries.first { $0.id == workerID }?.status == .interrupted }
        }

        let backends = LockedBox<[SessionID: ScriptedBackend]>([:])
        let second = AppStore(
            database: try GRDBMetadataStore(path: dbPath),
            worktrees: GitWorktreeManager(now: now), transcriptsDir: transcripts, now: now,
            backendFactory: { session in
                let backend = ScriptedBackend(now: now) { emitter, _ in
                    emitter.emit(.sessionStarted(SessionStarted(
                        backendSessionID: "be-\(session.id.rawValue)", model: "m",
                        cwd: session.worktreePath ?? "", toolNames: [])))
                    emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                    emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                }
                var values = backends.get()
                values[session.id] = backend
                backends.set(values)
                return backend
            })
        await second.loadProjects()
        await second.loadSessions()
        #expect(second.summaries.first { $0.id == workerID }?.status == .interrupted)
        #expect(backends.get()[supervisorID]?.lastResume == nil)

        let events = try #require(await second.transcriptEvents(supervisorID, afterSeq: 0)?.events)
        let notices = events.filter { event in
            if case .note(let note) = event.kind { return note.text.contains("Restart recovery") }
            return false
        }
        #expect(notices.count == 1)
    }
}
