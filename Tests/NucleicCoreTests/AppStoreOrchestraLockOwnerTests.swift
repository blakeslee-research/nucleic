import Foundation
import Testing

@testable import NucleicCore

/// `hydrangeaLockContextBatch()` resolves every live controller's Orchestra lock owner on the main
/// actor once per lock-ledger append. It must do that through one id → summary table
/// (`orchestraLockOwner(of:in:)`), not a linear scan of `summaries` per controller, and the answers
/// must be exactly the ones `orchestraLockOwner(of:)` gives.
@MainActor
@Suite("Orchestra lock owner resolution", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct AppStoreOrchestraLockOwnerTests {
    private let now: @Sendable () -> Date = {
        Date(timeIntervalSince1970: 1_700_000_000)
    }

    private struct Tree {
        let store: AppStore
        let supervisor: SessionID
        let worker: SessionID
        let nestedWorker: SessionID
        let topLevelChat: SessionID
        /// A worker spawned by an id that has no summary at all: its root does not exist.
        let orphanWorker: SessionID
        /// A worker spawned by a plain (non-Orchestra) chat: its root exists but is not active.
        let plainChatWorker: SessionID
    }

    private func makeTree(_ repo: GitTestRepo) async throws -> Tree {
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container).appendingPathComponent("transcripts"),
            now: now,
            backendFactory: { _ in
                ScriptedBackend { emitter, _ in
                    emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                }
            })
        let project = try #require(await store.addProject(
            name: "lock-owner", rootPath: repo.root, defaultBranch: "main"))
        let supervisor = try await store.createSession(
            in: project, title: "supervisor", prompt: "",
            effort: OrchestrationMode.effortSentinel, startRun: false)
        let worker = try await store.createSession(
            in: project, title: "worker", prompt: "", spawnedBy: supervisor, startRun: false)
        // A worker of a worker: the root is inherited, so it still rolls up under the supervisor.
        let nestedWorker = try await store.createSession(
            in: project, title: "nested", prompt: "", spawnedBy: worker, startRun: false)
        let topLevelChat = try await store.createSession(
            in: project, title: "chat", prompt: "", startRun: false)
        let orphanWorker = try await store.createSession(
            in: project, title: "orphan", prompt: "",
            spawnedBy: SessionID(rawValue: "no-such-supervisor"), startRun: false)
        let plainChatWorker = try await store.createSession(
            in: project, title: "plain-child", prompt: "", spawnedBy: topLevelChat,
            startRun: false)
        return Tree(
            store: store, supervisor: supervisor, worker: worker, nestedWorker: nestedWorker,
            topLevelChat: topLevelChat, orphanWorker: orphanWorker,
            plainChatWorker: plainChatWorker)
    }

    private func summaryTable(_ store: AppStore) -> [SessionID: SessionSummary] {
        Dictionary(store.summaries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    @Test func tableFormMatchesTheSingleSessionFormForEveryCase() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let tree = try await makeTree(repo)
        let store = tree.store
        let table = summaryTable(store)
        let ghost = SessionID(rawValue: "no-summary-for-this-id")

        // The cases are asserted against explicit expectations, not only against each other, so a
        // regression that moved BOTH forms the same way still fails.
        #expect(store.orchestraLockOwner(of: tree.supervisor) == nil)
        #expect(store.orchestraLockOwner(of: tree.worker) == tree.supervisor)
        #expect(store.orchestraLockOwner(of: tree.nestedWorker) == tree.supervisor)
        #expect(store.orchestraLockOwner(of: tree.topLevelChat) == nil)
        #expect(store.orchestraLockOwner(of: tree.orphanWorker) == nil)
        #expect(store.orchestraLockOwner(of: tree.plainChatWorker) == nil)
        #expect(store.orchestraLockOwner(of: ghost) == nil)

        for id in [
            tree.supervisor, tree.worker, tree.nestedWorker, tree.topLevelChat,
            tree.orphanWorker, tree.plainChatWorker, ghost,
        ] {
            #expect(
                store.orchestraLockOwner(of: id, in: table) == store.orchestraLockOwner(of: id),
                "table and scan forms disagree for \(id.rawValue)")
        }
    }

    /// The table form must resolve through the table ALONE: handed an empty one it cannot find even
    /// a session whose summary is live in `summaries`. That is the property that makes the batch
    /// free of the linear scan — there is no second path inside the helper to fall back to.
    @Test func tableFormReadsOnlyTheTableItIsGiven() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let tree = try await makeTree(repo)
        let store = tree.store
        #expect(store.orchestraLockOwner(of: tree.worker) == tree.supervisor)
        #expect(store.orchestraLockOwner(of: tree.worker, in: [:]) == nil)

        // A table missing only the root: the worker's own row resolves, its root does not.
        var withoutRoot = summaryTable(store)
        withoutRoot[tree.supervisor] = nil
        #expect(store.orchestraLockOwner(of: tree.worker, in: withoutRoot) == nil)
        #expect(store.orchestraLockOwner(of: tree.nestedWorker, in: withoutRoot) == nil)
    }

    @Test func batchReportsTheSameLockOwnersAsTheSingleSessionForm() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let tree = try await makeTree(repo)
        let store = tree.store
        let all = [
            tree.supervisor, tree.worker, tree.nestedWorker, tree.topLevelChat,
            tree.orphanWorker, tree.plainChatWorker,
        ]
        // Precondition, so the loop below cannot pass vacuously over an empty batch.
        for id in all { #expect(store.hasControllerForTesting(id)) }

        let contexts = await store.hydrangeaLockContextBatch()
        let owners = Dictionary(
            contexts.flatMap(\.sessions).map { ($0.sessionID, $0.lockOwnerSessionID) },
            uniquingKeysWith: { first, _ in first })
        for id in all {
            #expect(owners.keys.contains(id.rawValue), "\(id.rawValue) missing from the batch")
            #expect(
                owners[id.rawValue] ?? nil == store.orchestraLockOwner(of: id)?.rawValue,
                "batch owner differs for \(id.rawValue)")
        }
        #expect(owners[tree.worker.rawValue] ?? nil == tree.supervisor.rawValue)
        #expect(owners[tree.nestedWorker.rawValue] ?? nil == tree.supervisor.rawValue)
        #expect(owners[tree.supervisor.rawValue] ?? nil == nil)
        #expect(owners[tree.topLevelChat.rawValue] ?? nil == nil)
        #expect(owners[tree.orphanWorker.rawValue] ?? nil == nil)
        #expect(owners[tree.plainChatWorker.rawValue] ?? nil == nil)
    }

    /// A fan-out as wide as the busy Mac's: every worker of one supervisor, plus unrelated chats,
    /// each resolved to the supervisor in one batch.
    @Test func batchResolvesManyWorkersToTheirSupervisor() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let tree = try await makeTree(repo)
        let store = tree.store
        let project = try #require(store.projects.first)
        var workers: [SessionID] = []
        for index in 0..<12 {
            workers.append(try await store.createSession(
                in: project, title: "bulk-\(index)", prompt: "",
                spawnedBy: tree.supervisor, startRun: false))
        }

        let contexts = await store.hydrangeaLockContextBatch()
        let owners = Dictionary(
            contexts.flatMap(\.sessions).map { ($0.sessionID, $0.lockOwnerSessionID) },
            uniquingKeysWith: { first, _ in first })
        for id in workers {
            #expect(owners[id.rawValue] ?? nil == tree.supervisor.rawValue)
        }
    }
}
