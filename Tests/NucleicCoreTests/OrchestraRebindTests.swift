import Foundation
import Testing

@testable import NucleicCore

/// A restarted supervisor must be able to attach its persisted worker conversations to a fresh
/// in-memory coordinator. These tests exercise both restart boundaries: a new supervisor turn in
/// one process and reconstruction from the database in a new AppStore.
@MainActor
@Suite("Orchestra worker chat rebinding", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct OrchestraRebindTests {
    private let now: @Sendable () -> Date = {
        Date(timeIntervalSince1970: 1_700_000_000)
    }

    nonisolated private static func backend(
        for session: Session, turns: LockedBox<[SessionID: Int]>
    ) -> ScriptedBackend {
        ScriptedBackend { emitter, _ in
            var counts = turns.get()
            let turn = counts[session.id, default: 0] + 1
            counts[session.id] = turn
            turns.set(counts)
            emitter.emit(.sessionStarted(SessionStarted(
                backendSessionID: "backend-\(session.id.rawValue)", model: "worker-model",
                cwd: session.worktreePath ?? "", toolNames: [])))
            emitter.emit(.assistantText(TextChunk(
                messageID: "reply-\(turn)", text: "worker reply \(turn)", isPartial: false)))
            emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            emitter.emit(.runFinished(RunFinished(outcome: .completed)))
        }
    }

    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 5_000) async {
        var elapsed = 0
        while !condition(), elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    @Test func rebindContinuesTheSameWorkerChatAfterSupervisorTurnRestart() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let turns = LockedBox<[SessionID: Int]>([:])
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts"),
            now: now, backendFactory: { Self.backend(for: $0, turns: turns) })
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let supervisorID = try await store.createSession(
            in: project, title: "supervisor", effort: OrchestrationMode.effortSentinel)
        let supervisor = try #require(await store.liveSnapshot(supervisorID)).session

        let first = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "inspect", prompt: "first pass"),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = first else {
            Issue.record("expected initial worker spawn, got \(first)")
            return
        }
        await waitFor {
            store.summaries.first { $0.id == workerID }?.disposition == .completed
        }
        #expect(store.summaries.first { $0.id == workerID }?.archived == false)
        await waitFor { !store.hasLiveOrchestraWorkers(supervisorID) }
        #expect(turns.get()[workerID] == 1)

        // A supervisor turn ending destroys the live coordinator. The worker chat itself remains.
        await store.teardownOrchestra(supervisor: supervisorID)
        let rebound = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "inspect", prompt: "continue from your prior findings",
                rebindWorkerID: workerID),
            parent: supervisor, project: project)
        guard case .spawned(let reboundID, _, _) = rebound else {
            Issue.record("expected rebound worker, got \(rebound)")
            return
        }
        #expect(reboundID == workerID)

        let result = await store.superviseOrchestra(supervisor: supervisorID)
        guard case .completed(let completedID, _, _, _, let output) = result.events.last else {
            Issue.record("expected rebound completion, got \(result.events)")
            return
        }
        #expect(completedID == workerID)
        #expect(output == "worker reply 2")
        #expect(turns.get()[workerID] == 2)
        #expect(store.workerSummaries(for: supervisorID).map(\.id) == [workerID])
    }

    @Test func relaunchedStoreRestoresSupervisorToolsAndCanRebindPersistedWorker() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcripts = URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts")
        let turns = LockedBox<[SessionID: Int]>([:])
        let supervisorID: SessionID
        let workerID: SessionID
        /// Polls `condition` on the wall clock for up to 30 s; true when it held.
        func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while !condition() {
                if ContinuousClock.now >= deadline { return false }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return true
        }

        do {
            let store = AppStore(
                database: try GRDBMetadataStore(path: dbPath),
                worktrees: GitWorktreeManager(now: now), transcriptsDir: transcripts, now: now,
                backendFactory: { Self.backend(for: $0, turns: turns) })
            let project = try #require(await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main"))
            supervisorID = try await store.createSession(
                in: project, title: "supervisor", prompt: "plan",
                effort: OrchestrationMode.effortSentinel)
            try #require(await eventually {
                store.summaries.first { $0.id == supervisorID }?.status == .awaitingInput
            }, "supervisor never reached awaitingInput")
            let supervisor = try #require(await store.liveSnapshot(supervisorID)).session
            let spawned = await store.spawnOrchestraWorker(
                OrchestraWorkerRequest(task: "inspect", prompt: "first pass"),
                parent: supervisor, project: project)
            guard case .spawned(let id, _, _) = spawned else {
                Issue.record("expected initial worker spawn, got \(spawned)")
                return
            }
            workerID = id
            try #require(await eventually {
                store.summaries.first { $0.id == workerID }?.disposition == .completed
            }, "worker never completed")
            // The relaunch reads the worker's backend session ID from the database row, so wait
            // for the persisted copy rather than the in-memory summary.
            let reader = try GRDBMetadataStore(path: dbPath)
            var persisted = false
            let persistDeadline = ContinuousClock.now.advanced(by: .seconds(30))
            while !persisted, ContinuousClock.now < persistDeadline {
                let rows = (try? await reader.loadSessions(projectID: project.id)) ?? []
                persisted = rows.first { $0.id == workerID }?.backendSessionID != nil
                if !persisted { try? await Task.sleep(for: .milliseconds(10)) }
            }
            try #require(persisted, "worker backendSessionID never persisted")
            // A real relaunch tears the old store down before the new one opens the database.
            await store.stopForTesting()
        }

        let restoredBackends = LockedBox<[SessionID: ScriptedBackend]>([:])
        let restored = AppStore(
            database: try GRDBMetadataStore(path: dbPath),
            worktrees: GitWorktreeManager(now: now), transcriptsDir: transcripts, now: now,
            backendFactory: { session in
                let backend = Self.backend(for: session, turns: turns)
                var values = restoredBackends.get()
                values[session.id] = backend
                restoredBackends.set(values)
                return backend
            })
        await restored.loadProjects()
        await restored.loadSessions()
        let project = try #require(restored.projects.first)

        // Hydrating and continuing the supervisor proves reconstructed controllers receive every
        // Orchestra handler, not only their persisted effort marker.
        try await restored.sendInput(supervisorID, AgentInput(text: "continue supervising"))
        try #require(await eventually {
            restored.summaries.first { $0.id == supervisorID }?.status == .awaitingInput
        }, "restored supervisor never reached awaitingInput")
        let supervisorResume = try #require(restoredBackends.get()[supervisorID]?.lastResume)
        #expect(supervisorResume.orchestraWorkerSpawner != nil)
        #expect(supervisorResume.orchestraPlanHandler != nil)
        #expect(supervisorResume.orchestraSuperviseHandler != nil)
        #expect(supervisorResume.orchestraReplyToWorkerHandler != nil)
        #expect(supervisorResume.orchestraArchiveSubsessionHandler != nil)

        let supervisor = try #require(await restored.liveSnapshot(supervisorID)).session
        let rebound = await restored.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "inspect", prompt: "recover after the host crash",
                rebindWorkerID: workerID),
            parent: supervisor, project: project)
        guard case .spawned(let reboundID, _, _) = rebound else {
            Issue.record("expected persisted worker to rebind, got \(rebound)")
            return
        }
        #expect(reboundID == workerID)
        let result = await restored.superviseOrchestra(supervisor: supervisorID)
        #expect(result.events.contains { event in
            if case .completed(let id, _, _, _, let output) = event {
                return id == workerID && output == "worker reply 2"
            }
            return false
        })
        let workerResume = try #require(restoredBackends.get()[workerID]?.lastResume)
        #expect(workerResume.orchestraAskSupervisorHandler != nil)
    }

    @Test func supervisorCannotRebindAnotherChatsWorker() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let turns = LockedBox<[SessionID: Int]>([:])
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts"),
            now: now, backendFactory: { Self.backend(for: $0, turns: turns) })
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let ownerID = try await store.createSession(
            in: project, title: "owner", effort: OrchestrationMode.effortSentinel)
        let strangerID = try await store.createSession(
            in: project, title: "stranger", effort: OrchestrationMode.effortSentinel)
        let owner = try #require(await store.liveSnapshot(ownerID)).session
        let stranger = try #require(await store.liveSnapshot(strangerID)).session
        let spawned = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "private", prompt: "work"),
            parent: owner, project: project)
        guard case .spawned(let workerID, _, _) = spawned else { return }
        await waitFor {
            store.summaries.first { $0.id == workerID }?.disposition == .completed
        }
        await waitFor { !store.hasLiveOrchestraWorkers(ownerID) }

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "steal", prompt: "continue", rebindWorkerID: workerID),
            parent: stranger, project: project)
        guard case .denied(let message) = result else {
            Issue.record("expected cross-supervisor rebind denial, got \(result)")
            return
        }
        #expect(message.contains("was not spawned by this supervisor"))
        #expect(turns.get()[workerID] == 1)
    }

    /// A worker is dispatched for one task and one task only (LOCKING §11.6). Adjacent work in the
    /// same subsystem is still a different task, so re-binding under a different label is refused —
    /// and the supervisor's recourse, an ordinary spawn, hands back a genuinely separate worker
    /// rather than the accumulated context it tried to recycle.
    @Test func rebindUnderADifferentTaskIsDeniedAndNewWorkIsGivenANewWorker() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let turns = LockedBox<[SessionID: Int]>([:])
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts"),
            now: now, backendFactory: { Self.backend(for: $0, turns: turns) })
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let supervisorID = try await store.createSession(
            in: project, title: "supervisor", effort: OrchestrationMode.effortSentinel)
        let supervisor = try #require(await store.liveSnapshot(supervisorID)).session

        let spawned = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "audit the parser", prompt: "find the bugs"),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = spawned else {
            Issue.record("expected initial worker spawn, got \(spawned)")
            return
        }
        await waitFor {
            store.summaries.first { $0.id == workerID }?.disposition == .completed
        }
        await waitFor { !store.hasLiveOrchestraWorkers(supervisorID) }

        let denied = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "fix the parser", prompt: "now apply the fixes you found",
                rebindWorkerID: workerID),
            parent: supervisor, project: project)
        guard case .denied(let message) = denied else {
            Issue.record("expected mismatched-task rebind denial, got \(denied)")
            return
        }
        // The denial has to be actionable: it names both labels so the supervisor can see which
        // task the worker actually holds, and points at the spawn that does what it wanted.
        #expect(message.contains("audit the parser"))
        #expect(message.contains("fix the parser"))
        #expect(message.contains("nucleic_worker"))
        #expect(turns.get()[workerID] == 1)

        let replacement = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "fix the parser", prompt: "apply the fixes"),
            parent: supervisor, project: project)
        guard case .spawned(let replacementID, _, _) = replacement else {
            Issue.record("expected a fresh worker for the new task, got \(replacement)")
            return
        }
        #expect(replacementID != workerID)
        await waitFor {
            store.summaries.first { $0.id == replacementID }?.disposition == .completed
        }
        #expect(turns.get()[workerID] == 1)
        #expect(turns.get()[replacementID] == 1)
    }

    /// The gate is equality under light normalization, not string identity. Whitespace and case are
    /// how the *same* label gets retyped a turn later, and stranding a legitimate recovery over a
    /// stray capital would be a worse failure than the recycling the rule exists to stop.
    @Test func rebindAcceptsTheSameTaskRetypedWithDifferentCaseAndSpacing() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let turns = LockedBox<[SessionID: Int]>([:])
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts"),
            now: now, backendFactory: { Self.backend(for: $0, turns: turns) })
        let project = try #require(await store.addProject(
            name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let supervisorID = try await store.createSession(
            in: project, title: "supervisor", effort: OrchestrationMode.effortSentinel)
        let supervisor = try #require(await store.liveSnapshot(supervisorID)).session

        let spawned = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(task: "audit the parser", prompt: "find the bugs"),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = spawned else {
            Issue.record("expected initial worker spawn, got \(spawned)")
            return
        }
        await waitFor {
            store.summaries.first { $0.id == workerID }?.disposition == .completed
        }
        await waitFor { !store.hasLiveOrchestraWorkers(supervisorID) }
        await store.teardownOrchestra(supervisor: supervisorID)

        let rebound = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "  Audit   The Parser ", prompt: "one clarification on your report",
                rebindWorkerID: workerID),
            parent: supervisor, project: project)
        guard case .spawned(let reboundID, _, _) = rebound else {
            Issue.record("expected the same task to rebind, got \(rebound)")
            return
        }
        #expect(reboundID == workerID)
        let result = await store.superviseOrchestra(supervisor: supervisorID)
        #expect(result.events.contains { event in
            if case .completed(let id, _, _, _, let output) = event {
                return id == workerID && output == "worker reply 2"
            }
            return false
        })
        #expect(turns.get()[workerID] == 2)
        #expect(store.workerSummaries(for: supervisorID).map(\.id) == [workerID])
    }
}
