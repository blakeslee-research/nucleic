import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaTestSupport

@testable import NucleicCore

/// The unified local/remote sidebar model (mesh session sync): peer Macs' projects and
/// sessions map into the same `ProjectSummary` / `SessionSummary` shapes the local sidebar
/// renders, interleave through the same list/lookup APIs, and dispatch the same verbs — so
/// the interface represents both origins identically, differentiated only by origin fields.
@MainActor
@Suite("Mesh unified sidebar", .serialized, .isolatedContainerSettings)
struct MeshUnifiedSidebarTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    private func wireSession(
        _ id: String, project: String = "remote-p1", projectName: String = "Remote Project",
        title: String = "remote chat", favorite: Bool = false, archived: Bool = false,
        updatedAt: Date? = nil, lastUserMessageAt: Date? = nil
    ) -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: project, projectName: projectName,
            backend: .claudeCode, status: .running, disposition: nil, title: title,
            branch: "nucleic/x", lastSeq: 3, diffStat: DiffStat(filesChanged: 1, added: 2, removed: 1),
            pendingApprovalCount: 1, favorite: favorite, archived: archived,
            model: "claude-x", effort: "high", auto: true,
            updatedAt: updatedAt ?? t0, lastUserMessageAt: lastUserMessageAt)
    }

    /// A connected peer that advertises unified-projection readiness (§10.7). Since Phase 3 a peer
    /// contributes session rows, transfer destinations and dispatch candidacy only when both halves
    /// of the gate are positively observed, so these fixtures mint a *current* build's card — the
    /// case each test was written to pin. The deliberately-unready peer lives in
    /// `UnifiedProjectionEndToEndTests`, where the hard block is the subject.
    private func peer(
        _ deviceID: String = "peer-A", label: String = "Studio",
        kind: PeerKind = .mac,
        sessions: [WireSessionSummary] = [], projects: [WireProject] = [],
        activity: [ActivityDay] = []
    ) -> PeerClient.PeerPresence {
        MeshReadinessFixture.readyPeer(
            deviceID, label: label, kind: kind,
            sessions: sessions,
            dashboard: projects.isEmpty && activity.isEmpty ? nil : DashboardSnapshot(
                counts: DashboardCounts(
                    projects: projects.count, chats: sessions.count, activeChats: 0,
                    messages: 0, activeDays: 0, tokens: 0),
                activity: activity, projects: projects, todos: []))
    }

    // MARK: Wire → local summary mapping

    // MARK: Unified project list + lookup

    // MARK: Unified session lists

    // MARK: Selection routing

    @Test func openSessionRoutesRemoteAndLocalRecordsWin() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let localID = try await store.createSession(in: project, title: "mine", prompt: "")

        await store.applyMeshPeersForTesting([peer(sessions: [wireSession("s-remote")])])

        // The one selection path: assigning the id routes remotely on its own.
        store.openSessionID = SessionID(rawValue: "s-remote")
        #expect(store.openHostID == "peer-A")
        #expect(store.openSession?.title == "remote chat")
        #expect(store.openSession?.worktreePath == nil)

        // The summary-shaped opener does the same.
        store.openSessionID = nil
        let remoteProject = try #require(store.projectSummary(ProjectID(rawValue: "remote-p1")))
        let summary = try #require(store.summaries(for: remoteProject).first)
        store.openSession(summary)
        #expect(store.openSessionID?.rawValue == "s-remote")
        #expect(store.openHostID == "peer-A")

        // A local record with the same id shadows the remote copy (tombstone guard).
        await store.applyMeshPeersForTesting([peer(sessions: [wireSession(localID.rawValue, title: "imposter")])])
        store.openSessionID = localID
        #expect(store.openHostID == nil)
        #expect(store.remoteSessionLocation(localID) == nil)
    }

    /// After a transfer between two OTHER Macs, both peers mirror the same SessionID — the
    /// old owner as a moved-away tombstone, the new owner live. Routing must bind to the
    /// live copy regardless of peer order, and an explicit open of the live row must honor
    /// the caller's host even when the roster lookup would pick the tombstone's.
    @Test func routingPrefersLiveCopyOverPeerTombstone() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        var tombstone = wireSession("s-x", title: "moved away")
        tombstone = WireSessionSummary(
            sessionID: tombstone.sessionID, projectID: tombstone.projectID,
            projectName: tombstone.projectName, backend: tombstone.backend,
            status: tombstone.status, title: tombstone.title, branch: tombstone.branch,
            lastSeq: tombstone.lastSeq, diffStat: nil, archived: true, updatedAt: t0,
            movedTo: MovedDestination(deviceID: "peer-B", deviceName: "Studio"))
        // "Air" sorts before "Studio", so a naive first-match lookup would pick the tombstone.
        await store.applyMeshPeersForTesting([
            peer("peer-A", label: "Air", sessions: [tombstone]),
            peer("peer-B", label: "Studio", sessions: [wireSession("s-x", title: "live twin")]),
        ])

        let location = try #require(store.remoteSessionLocation(SessionID(rawValue: "s-x")))
        #expect(location.deviceID == "peer-B")
        #expect(location.summary.movedTo == nil)

        // Explicit open of the live row binds to the clicked host.
        let studioProject = ProjectSummary(
            id: ProjectID(rawValue: "remote-p1"), name: "Remote Project", hostID: "peer-B")
        let live = try #require(store.summaries(for: studioProject).first)
        store.openSession(live)
        #expect(store.openHostID == "peer-B")
    }

    // MARK: Owner-side broadcasts that keep viewers' mirrors fresh

    @Test func favoriteAndDeleteBroadcastToViewers() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        let project = try #require(await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(in: project, title: "watched", prompt: "")

        let collected = Collector()
        let stream = await store.broadcasts()
        let consumer = Task { for await b in stream { await collected.add(b) } }
        defer { consumer.cancel() }

        // A local favorite toggle (a mutation that emits no transcript event) reaches viewers.
        await store.setSessionFavorite(sessionID, true)
        let updated = await collected.waitFor { broadcasts in
            broadcasts.contains {
                if case .sessionUpdated(let s) = $0 { return s.sessionID == sessionID && s.favorite }
                return false
            }
        }
        #expect(updated)

        // A deletion pushes the whole refreshed list, so viewers drop the row immediately.
        await store.deleteSession(sessionID)
        let removed = await collected.waitFor { broadcasts in
            broadcasts.contains {
                if case .sessionList(let list) = $0 { return !list.contains { $0.sessionID == sessionID } }
                return false
            }
        }
        #expect(removed)
    }

    // MARK: Transfer destinations for a chat this Mac doesn't own

    // MARK: Transfer to a Hydrangea Cloud runner

    // MARK: One project per repo, whatever device it's on

}

/// Apply the fake roster through both steps of the live peer feed. Kept in this fixture file so
/// `Support.swift` contains only the shared READY-presence builder requested by the Phase-3 audit.
@MainActor
private extension AppStore {
    func applyMeshPeersForTesting(
        _ peers: [PeerClient.PeerPresence], timeoutMs: Int = 8000
    ) async {
        setMeshPeersForTesting(peers)
        await projectionFoldPeers(peers)
        let expected = Set(
            peers.filter { $0.connected && $0.deviceID != projectionLocalHostID }.map(\.deviceID))
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            await projectionPublish()
            let actual = Set(projection.hosts
                .filter { $0.id != projectionLocalHostID }.map(\.id))
            if actual == expected { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// Collects host broadcasts off the main actor so tests can await a matching one.
private actor Collector {
    private var broadcasts: [HostBroadcast] = []
    func add(_ b: HostBroadcast) { broadcasts.append(b) }
    func waitFor(
        _ predicate: @Sendable ([HostBroadcast]) -> Bool, tries: Int = 200
    ) async -> Bool {
        for _ in 0..<tries {
            if predicate(broadcasts) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return predicate(broadcasts)
    }
}
