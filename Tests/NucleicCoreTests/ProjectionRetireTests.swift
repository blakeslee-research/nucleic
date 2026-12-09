import Foundation
import HydrangeaMesh
import HydrangeaProjectionStore
import HydrangeaProtocol
import NucleicProjection
import Testing

@testable import NucleicCore

/// The previous projection is released off the main actor.
///
/// `projectionAcceptFold` replaces the published `NucleicProjection`, a whole-mesh value tree whose
/// last release used to land on the main thread (63 of 355 main-thread samples in a 1042 hang
/// report). The store now parks the old value in a `ProjectionRetireBox` and hands the box to a
/// utility queue that clears it. These tests go through the store's real accept path
/// (`projectionPublish`) and pin: the new projection is published at once, the previous one is
/// handed off exactly once per accepted fold (none for the empty placeholder the store starts
/// with), and the box is cleared on a thread that is not the main thread. Nothing here depends on
/// timing: the hand-off queue is drained with a synchronous barrier, not a sleep.
@MainActor
@Suite("Projection retire", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct ProjectionRetireTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// Collects the retire seam's callbacks, which arrive on the retire queue.
    private final class Retirements: @unchecked Sendable {
        struct Event: Equatable {
            let revision: UInt64
            let clearedOnMainThread: Bool
        }
        private let lock = NSLock()
        private var events: [Event] = []
        func record(_ revision: UInt64, _ onMain: Bool) {
            lock.withLock { events.append(Event(revision: revision, clearedOnMainThread: onMain)) }
        }
        var all: [Event] { lock.withLock { events } }
    }

    private func makeStore() -> AppStore {
        let transcriptsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("projection-retire-\(UUID().uuidString)", isDirectory: true)
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: transcriptsDir, now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
        store.projectionLocalReady = true
        return store
    }

    private func session(_ id: String, title: String) -> HydrangeaProtocol.SessionSummary {
        HydrangeaProtocol.SessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "retire-project",
            projectName: "Retire Project", backend: .claudeCode, status: .running, title: title,
            branch: "nucleic/retire", lastSeq: 1, diffStat: nil, pendingApprovalCount: 0,
            updatedAt: t0, createdAt: t0)
    }

    /// Binds the loopback host and seeds one row, so the first publish folds a non-empty
    /// projection. Returns what later publishes need.
    private func seed(
        _ store: AppStore, title: String = "first"
    ) async -> (hostID: String, connection: HydrangeaProjectionConnectionID)? {
        guard let binding = await store.projectionLocalBinding() else {
            Issue.record("the loopback did not bind")
            return nil
        }
        await store.projectionStore.replaceSessions(
            [session("retire-s1", title: title)], for: binding.hostID,
            connection: binding.connection)
        return (binding.hostID, binding.connection)
    }

    /// Publishes with the retire seam attached to this task, then waits for the hand-off queue to
    /// empty so every callback has landed.
    private func observedPublish(_ store: AppStore, into log: Retirements) async {
        await ProjectionRetirer.$observer.withValue({ revision, onMain in
            log.record(revision, onMain)
        }) {
            await store.projectionPublish()
        }
        ProjectionRetirer.drain()
    }

    @Test("the new projection is published immediately and the previous one retired exactly once")
    func acceptPublishesAtOnceAndRetiresThePreviousOnce() async throws {
        let store = makeStore()
        let seeded = try #require(await seed(store, title: "first"))
        await store.projectionPublish()
        let published = store.projection
        let key = NucleicProjectionSessionKey(
            hostID: seeded.hostID, sessionID: SessionID(rawValue: "retire-s1"))
        #expect(published.sessionRow(key)?.title == "first")

        await store.projectionStore.upsertSession(
            session("retire-s1", title: "second"), for: seeded.hostID,
            connection: seeded.connection)
        let folds = store.projectionFoldCount
        let log = Retirements()
        await observedPublish(store, into: log)

        #expect(store.projectionFoldCount == folds + 1)
        // Immediately after the accept — before the retire queue has been waited on — the
        // published projection is already the new one.
        #expect(store.projection.sessionRow(key)?.title == "second")
        #expect(store.projection.revision != published.revision)
        // The previous projection was handed off once, named by its own revision, and its box was
        // cleared off the main thread.
        #expect(log.all == [.init(revision: published.revision, clearedOnMainThread: false)])
    }

    /// Canary 1053 (2026-12-08): folds published faster than the retire queue freed the trees they
    /// replaced, and the parked trees grew to 232 GB before jetsam killed the app. With the queue
    /// held busy, folds go through until `backlogLimit` hand-offs wait; the next one waits until
    /// the queue drains, then publishes the newest state.
    @Test("a fold waits while the retire backlog is full, then publishes the newest state")
    func foldWaitsForAFullRetireBacklog() async throws {
        let store = makeStore()
        let seeded = try #require(await seed(store, title: "v0"))
        await store.projectionPublish()  // replaces the empty placeholder: nothing retired
        ProjectionRetirer.drain()
        let key = NucleicProjectionSessionKey(
            hostID: seeded.hostID, sessionID: SessionID(rawValue: "retire-s1"))
        let release = ProjectionRetirer.blockQueueForTesting()
        var released = false
        defer { if !released { release() } }

        // Fill the backlog: each accepted fold hands one tree to the blocked queue. Counted rather
        // than fixed, because the queue is process-wide and another suite may have a hand-off in it.
        var step = 0
        while ProjectionRetirer.pendingCount < ProjectionRetirer.backlogLimit {
            step += 1
            await store.projectionStore.upsertSession(
                session("retire-s1", title: "v\(step)"), for: seeded.hostID,
                connection: seeded.connection)
            await store.projectionPublish()
            #expect(store.projection.sessionRow(key)?.title == "v\(step)")
        }
        let lastPublished = store.projection.sessionRow(key)?.title

        // The next fold must wait for the queue.
        await store.projectionStore.upsertSession(
            session("retire-s1", title: "blocked"), for: seeded.hostID,
            connection: seeded.connection)
        let folds = store.projectionFoldCount
        let waiting = Task { @MainActor in await store.projectionPublish() }
        for _ in 0..<20 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(store.projectionFoldCount == folds)
        #expect(store.projection.sessionRow(key)?.title == lastPublished)

        // A newer change arrives while it waits; the fold that follows carries it.
        await store.projectionStore.upsertSession(
            session("retire-s1", title: "newest"), for: seeded.hostID,
            connection: seeded.connection)
        released = true
        release()
        await waiting.value
        #expect(store.projection.sessionRow(key)?.title == "newest")
        #expect(store.projectionFoldCount == folds + 1)
        ProjectionRetirer.drain()
    }

}

/// `refreshMeshLockFold` folds the lock ledger of every Nucleic-controlled project. It used to get
/// them from `sidebarProjects` (a `ProjectSummary` for every project, sorted, each asking
/// `ProjectCloner.controlBase` for the home directory); `meshLockFoldProjectIDs` answers from the
/// underlying projects. The old computation is run in the test, so the equivalence is pinned.
@MainActor
@Suite("Mesh lock fold project set", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct MeshLockFoldProjectSetTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore(repo: GitTestRepo) -> AppStore {
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: transcriptsDir, now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
    }

    private func wireSession(_ id: String, project: String, projectName: String)
        -> WireSessionSummary
    {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: project, projectName: projectName,
            backend: .claudeCode, status: .running, disposition: nil, title: "chat",
            branch: "nucleic/x", lastSeq: 1, diffStat: nil, pendingApprovalCount: 0,
            favorite: false, archived: false, model: "m", effort: "high", auto: false,
            updatedAt: t0, lastUserMessageAt: nil)
    }

    private func peer(
        _ deviceID: String, connected: Bool = true, sessions: [WireSessionSummary] = [],
        projects: [WireProject]
    ) -> PeerClient.PeerPresence {
        MeshReadinessFixture.readyPeer(
            deviceID, label: deviceID, connected: connected, sessions: sessions,
            dashboard: DashboardSnapshot(
                counts: DashboardCounts(
                    projects: projects.count, chats: sessions.count, activeChats: 0,
                    messages: 0, activeDays: 0, tokens: 0),
                activity: [], projects: projects, todos: []))
    }

}
