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

    @Test("an accepted fold over the empty placeholder hands nothing off")
    func firstAcceptHandsNothingOff() async throws {
        let store = makeStore()
        _ = try #require(await seed(store))
        // Binding the loopback host runs a rebind, which publishes a host-only projection of its
        // own (hosts, no rows). Put the store back on the placeholder it starts with, so the next
        // accepted fold is the first one over nothing.
        store.projection = .empty(localHostID: "")
        #expect(store.projection.sessionRows.isEmpty, "nothing has been published yet")

        let log = Retirements()
        await observedPublish(store, into: log)

        #expect(!store.projection.sessionRows.isEmpty, "the first fold was published")
        #expect(log.all.isEmpty, "the empty placeholder is not worth a hand-off")
    }

    @Test("the host-only projection a rebind publishes is a real value and is handed off")
    func rebindPublishedProjectionIsRetired() async throws {
        let store = makeStore()
        _ = try #require(await seed(store))
        let rebound = store.projection
        #expect(!rebound.hosts.isEmpty, "the rebind published the loopback host")
        #expect(rebound.sessionRows.isEmpty)

        let log = Retirements()
        await observedPublish(store, into: log)

        #expect(!store.projection.sessionRows.isEmpty)
        #expect(log.all == [.init(revision: rebound.revision, clearedOnMainThread: false)])
    }

    @Test("a burst of folds hands each previous projection off once, in order")
    func burstRetiresEachPreviousOnceInOrder() async throws {
        let store = makeStore()
        let seeded = try #require(await seed(store, title: "t0"))
        await store.projectionPublish()

        let log = Retirements()
        var expectedRevisions: [UInt64] = []
        for step in 1...5 {
            expectedRevisions.append(store.projection.revision)
            await store.projectionStore.upsertSession(
                session("retire-s1", title: "t\(step)"), for: seeded.hostID,
                connection: seeded.connection)
            let folds = store.projectionFoldCount
            await observedPublish(store, into: log)
            #expect(store.projectionFoldCount == folds + 1, "step \(step) folded once")
        }

        #expect(log.all.map(\.revision) == expectedRevisions)
        #expect(log.all.allSatisfy { !$0.clearedOnMainThread })
    }

    @Test("a publish that changes nothing retires nothing")
    func unchangedPublishRetiresNothing() async throws {
        let store = makeStore()
        _ = try #require(await seed(store))
        await store.projectionPublish()
        let folds = store.projectionFoldCount

        let log = Retirements()
        await observedPublish(store, into: log)

        #expect(store.projectionFoldCount == folds, "equal inputs skip the fold")
        #expect(log.all.isEmpty)
    }

    @Test("the box releases its content on the retire queue, not the caller")
    func boxIsClearedOffTheMainThread() async throws {
        let store = makeStore()
        _ = try #require(await seed(store))
        await store.projectionPublish()

        let box = try #require(ProjectionRetireBox.holding(store.projection))
        #expect(!box.isCleared)
        #expect(ProjectionRetireBox.holding(.empty(localHostID: "x")) == nil)

        let log = Retirements()
        ProjectionRetirer.$observer.withValue({ log.record($0, $1) }) {
            ProjectionRetirer.retire(box)
        }
        ProjectionRetirer.drain()

        #expect(box.isCleared)
        #expect(log.all == [.init(revision: box.revision, clearedOnMainThread: false)])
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

    private func wireProject(_ id: String, _ name: String, controlled: Bool) -> WireProject {
        WireProject(
            id: ProjectID(rawValue: id), name: name, defaultBranch: "main", sessionCount: 0,
            activeCount: 0, isNucleicControlled: controlled)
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

    @Test("the project ids equal the controlled ones of sidebarProjects, local and peer")
    func equalsTheControlledSidebarProjects() async throws {
        let controlledRepo = try await GitTestRepo(controlled: true)
        defer { controlledRepo.cleanup() }
        let plainRepo = try await GitTestRepo()
        defer { plainRepo.cleanup() }
        let store = makeStore(repo: plainRepo)
        let controlled = try #require(await store.addProject(
            name: "Ctl-Local", rootPath: controlledRepo.root, defaultBranch: "main"))
        let plain = try #require(await store.addProject(
            name: "plain-local", rootPath: plainRepo.root, defaultBranch: "main"))
        #expect(controlled.isNucleicControlled)
        #expect(!plain.isNucleicControlled)

        store.setMeshPeersForTesting([
            peer(
                "peer-A",
                sessions: [
                    // A header synthesized from a session row, for a project the dashboard
                    // doesn't list: never controlled.
                    wireSession("s1", project: "peer-synth", projectName: "synth"),
                ],
                projects: [
                    // Same id as our controlled local project: our copy is the one row.
                    wireProject(controlled.id.rawValue, "Ctl-Local", controlled: true),
                    // A different id, but the same name as a local project: matched by name.
                    wireProject("peer-by-name", "CTL-LOCAL", controlled: true),
                    wireProject("peer-ctl-1", "peerctl1", controlled: true),
                    wireProject("peer-plain", "peerplain", controlled: false),
                ]),
            // Lists peer-ctl-1 again: two summaries, one id.
            peer(
                "peer-B",
                projects: [
                    wireProject("peer-ctl-1", "peerctl1", controlled: true),
                    wireProject("peer-ctl-3", "peerctl3", controlled: true),
                ]),
            // Disconnected: takes its projects with it.
            peer("peer-C", connected: false, projects: [
                wireProject("peer-ctl-off", "peerctloff", controlled: true),
            ]),
        ])

        // The old computation, run here.
        let old = store.sidebarProjects.filter(\.isNucleicControlled).map(\.id)
        let new = store.meshLockFoldProjectIDs()

        #expect(Set(new) == Set(old))
        #expect(new.count == Set(new).count, "each project is folded once")
        // The fixture really exercises each branch.
        #expect(Set(new) == [
            controlled.id, ProjectID(rawValue: "peer-ctl-1"), ProjectID(rawValue: "peer-ctl-3"),
        ])
        #expect(old.count > new.count, "the old list repeated the id two peers share")
    }

    @Test("no peers: the local controlled projects only")
    func localOnly() async throws {
        let controlledRepo = try await GitTestRepo(controlled: true)
        defer { controlledRepo.cleanup() }
        let store = makeStore(repo: controlledRepo)
        let controlled = try #require(await store.addProject(
            name: "ctl", rootPath: controlledRepo.root, defaultBranch: "main"))

        #expect(store.meshLockFoldProjectIDs() == [controlled.id])
        #expect(Set(store.sidebarProjects.filter(\.isNucleicControlled).map(\.id))
            == Set(store.meshLockFoldProjectIDs()))

        store.setMeshPeersForTesting([])
        #expect(store.meshLockFoldProjectIDs() == [controlled.id])
    }
}
