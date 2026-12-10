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
            OrchestraWorkerRequest(task: "inspect", prompt: "first pass", readOnly: true),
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
                rebindWorkerID: workerID, readOnly: true),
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
            OrchestraWorkerRequest(task: "private", prompt: "work", readOnly: true),
            parent: owner, project: project)
        guard case .spawned(let workerID, _, _) = spawned else { return }
        await waitFor {
            store.summaries.first { $0.id == workerID }?.disposition == .completed
        }
        await waitFor { !store.hasLiveOrchestraWorkers(ownerID) }

        let result = await store.spawnOrchestraWorker(
            OrchestraWorkerRequest(
                task: "steal", prompt: "continue", rebindWorkerID: workerID, readOnly: true),
            parent: stranger, project: project)
        guard case .denied(let message) = result else {
            Issue.record("expected cross-supervisor rebind denial, got \(result)")
            return
        }
        #expect(message.contains("was not spawned by this supervisor"))
        #expect(turns.get()[workerID] == 1)
    }

}
