import Foundation
import HydrangeaMesh
import HydrangeaProjectionStore
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// A paired Mac's mesh link dropping must not wipe its chats from the sidebar. The viewer holds the
/// dropped Mac's last-known rows, marked stale, for `SidebarMeshStatus.reconnectGrace` — the
/// sidebar's own "Reconnecting…" window — so a redial inside it replaces them with the fresh
/// snapshot without a gap, and only a Mac that stays gone has them removed. A Mac that left the
/// mesh outright (dropped from the roster) takes its rows immediately.
///
/// "Time" here is `meshPeerMissingSince`, the one clock the grace reads: a test backdates a Mac's
/// drop instead of sleeping fifteen seconds.
@MainActor
@Suite("Sidebar peer disconnect grace", .serialized, .isolatedContainerSettings)
struct SidebarPeerDisconnectGraceTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let studio = "studio-mac"

    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        store.syncHostName = "Viewer Mac"
        return store
    }

    private func wireSession(_ id: String, title: String = "studio chat") -> WireSessionSummary {
        WireSessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "studio-project",
            projectName: "Studio Project", backend: .claudeCode, status: .running,
            disposition: nil, title: title, branch: "nucleic/x", lastSeq: 3,
            diffStat: DiffStat(filesChanged: 1, added: 2, removed: 1),
            pendingApprovalCount: 0, favorite: false, archived: false,
            model: "claude-x", effort: "high", auto: true,
            updatedAt: t0, lastUserMessageAt: t0, createdAt: t0)
    }

    private func presence(
        connected: Bool = true, sessions: [WireSessionSummary] = []
    ) -> PeerClient.PeerPresence {
        MeshReadinessFixture.readyPeer(
            studio, label: "Studio", connected: connected, sessions: sessions)
    }

    /// Bring the Mac online with `sessions`, the way the live feed does: presence first, then the
    /// projection fold.
    private func connect(_ store: AppStore, sessions: [WireSessionSummary]) async {
        let peers = [presence(sessions: sessions)]
        store.setMeshPeersForTesting(peers)
        await store.projectionFoldPeers(peers)
    }

    /// Drop the Mac's link. `meshPeers` is assigned first (which stamps its drop time), then the
    /// roster is folded, exactly as `foldHydrangeaPeerSnapshot` orders them.
    private func drop(_ store: AppStore) async {
        let peers = [presence(connected: false)]
        store.setMeshPeersForTesting(peers)
        await store.projectionFoldPeers(peers)
    }

    private func sessionIDs(_ store: AppStore) async -> [String] {
        await store.projectionStore.host(studio)?.sessions.map(\.sessionID.rawValue).sorted() ?? []
    }

    // MARK: - The pure window

    @Test func theGraceRunsFromTheDropAndLapsesAtTheSidebarsOwnDeadline() {
        let dropped = t0
        #expect(
            SidebarMeshStatus.graceRemaining(missingSince: dropped, now: dropped)
                == SidebarMeshStatus.reconnectGrace)
        #expect(
            SidebarMeshStatus.graceRemaining(
                missingSince: dropped, now: dropped.addingTimeInterval(14)) == 1)
        #expect(
            SidebarMeshStatus.graceRemaining(
                missingSince: dropped,
                now: dropped.addingTimeInterval(SidebarMeshStatus.reconnectGrace)) == nil)
        #expect(
            SidebarMeshStatus.graceRemaining(
                missingSince: dropped, now: dropped.addingTimeInterval(60)) == nil)
    }

    @Test func aMacNeverSeenDroppingHasNoGraceToHoldRowsThrough() {
        #expect(SidebarMeshStatus.graceRemaining(missingSince: nil, now: t0) == nil)
    }

    // MARK: - Retained and stale

    @Test func aDropKeepsTheRowsAndMarksThemStaleNotUpdateRequired() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await connect(store, sessions: [wireSession("a"), wireSession("b")])
        #expect(await sessionIDs(store) == ["a", "b"])

        await drop(store)

        #expect(await sessionIDs(store) == ["a", "b"])
        let host = try #require(await store.projectionStore.host(studio))
        #expect(host.connectivity == .connecting)
        #expect(host.capabilities != nil)
        #expect(host.availability == .ready)

        // The store's first projection use (the `connect` above) binds this Mac's loopback, and
        // that bind holds publication until its staged fold lands; `projectionPublish` returns at
        // once inside the hold. Wait the bind out, so the publish below is the one that lands.
        _ = await store.projectionLocalBinding()
        await store.projectionPublish()
        #expect(store.projectionRows.filter { $0.hostID == studio }.count == 2)
        #expect(store.projection.updateRequiredEntries.isEmpty)
    }

    @Test func foldingAgainInsideTheGraceLeavesTheStaleRowsAlone() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await connect(store, sessions: [wireSession("a")])
        await drop(store)
        let held = try #require(await store.projectionStore.currentConnection(for: studio))

        // Another peer's change re-folds the whole roster.
        await store.projectionFoldPeers([presence(connected: false)])

        #expect(await sessionIDs(store) == ["a"])
        #expect(await store.projectionStore.currentConnection(for: studio) == held)
    }

    // MARK: - Reconnect inside the grace

    @Test func aRedialInsideTheGraceReplacesTheStaleRowsWithoutAGap() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await connect(store, sessions: [wireSession("old")])
        let before = try #require(await store.projectionStore.currentConnection(for: studio))
        await drop(store)

        // Every store snapshot from here on must still carry the Mac's rows: a gap would show up
        // as a published state with the host's rows empty.
        let witness = GapWitness(host: studio)
        let watching = Task { @MainActor in
            for await change in store.projectionStore.changes() {
                await witness.observe(change)
            }
        }
        defer { watching.cancel() }

        await connect(store, sessions: [wireSession("fresh")])
        await Task.yield()

        #expect(await sessionIDs(store) == ["fresh"])
        let host = try #require(await store.projectionStore.host(studio))
        #expect(host.connectivity == .connected(transport: .lan))
        let after = try #require(await store.projectionStore.currentConnection(for: studio))
        #expect(after != before)
        #expect(await witness.sawEmptyRows == false)
    }

    @Test func aRedialDoesNotReviveTheDeadSocketsAuthority() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await connect(store, sessions: [wireSession("old")])
        let dead = try #require(await store.projectionStore.currentConnection(for: studio))
        await drop(store)
        await connect(store, sessions: [wireSession("fresh")])

        await store.projectionStore.upsertSession(
            wireSession("ghost"), for: studio, connection: dead)
        #expect(await sessionIDs(store) == ["fresh"])
    }

    // MARK: - Grace expiry

    @Test func theRowsGoOnceTheGraceLapsesAndNothingFoldsInTheMeantime() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await connect(store, sessions: [wireSession("a")])
        await drop(store)

        // Still inside the window: the expiry pass leaves the rows.
        await store.projectionExpireStalePeers()
        #expect(await sessionIDs(store) == ["a"])

        store.meshPeerMissingSince[studio] = Date().addingTimeInterval(
            -SidebarMeshStatus.reconnectGrace - 1)
        await store.projectionExpireStalePeers()

        #expect(await sessionIDs(store).isEmpty)
        let host = try #require(await store.projectionStore.host(studio))
        #expect(host.connectivity == .disconnected)
        #expect(host.capabilities == nil)
    }

    @Test func aRosterFoldPastTheGraceRemovesTheRowsAsItAlwaysDid() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await connect(store, sessions: [wireSession("a")])
        await drop(store)
        store.meshPeerMissingSince[studio] = Date().addingTimeInterval(
            -SidebarMeshStatus.reconnectGrace - 1)

        await store.projectionFoldPeers([presence(connected: false)])

        #expect(await sessionIDs(store).isEmpty)
        #expect(await store.projectionStore.host(studio)?.connectivity == .disconnected)
    }

    @Test func theExpiryPassSparesAMacThatCameBack() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await connect(store, sessions: [wireSession("a")])
        await drop(store)
        store.meshPeerMissingSince[studio] = Date().addingTimeInterval(
            -SidebarMeshStatus.reconnectGrace - 1)

        // The roster says it is back; the fold that applies that hasn't run yet.
        store.setMeshPeersForTesting([presence(sessions: [wireSession("fresh")])])
        await store.projectionExpireStalePeers()

        // The pass must not have retired anything the reconnect fold is about to refresh.
        await store.projectionFoldPeers([presence(sessions: [wireSession("fresh")])])
        #expect(await sessionIDs(store) == ["fresh"])
        #expect(await store.projectionStore.host(studio)?.connectivity == .connected(transport: .lan))
    }

    // MARK: - Leaving outright, and never having been seen

    @Test func aMacThatLeftTheRosterTakesItsRowsImmediatelyEvenInsideTheGrace() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await connect(store, sessions: [wireSession("a")])
        await drop(store)
        #expect(await sessionIDs(store) == ["a"])

        store.setMeshPeersForTesting([])
        await store.projectionFoldPeers([])

        #expect(await store.projectionStore.host(studio) == nil)
    }

    @Test func aStaleMacThatThenLeavesTheRosterIsForgottenToo() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await connect(store, sessions: [wireSession("a")])
        await drop(store)
        await store.projectionFoldPeers([])
        #expect(await store.projectionStore.host(studio) == nil)
        #expect(await store.projectionStore.currentConnection(for: studio) == nil)
    }

    /// Folding a disconnected roster that `meshPeers` never saw drop (no stamped drop time) has no
    /// window to hold anything through, so it removes the rows exactly as before the grace existed.
    @Test func aDisconnectNobodyStampedStillClearsAtOnce() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let store = makeStore(repo: repo)
        await store.projectionFoldPeers([presence(sessions: [wireSession("a")])])
        #expect(await sessionIDs(store) == ["a"])
        #expect(store.meshPeerMissingSince[studio] == nil)

        await store.projectionFoldPeers([presence(connected: false)])

        #expect(await sessionIDs(store).isEmpty)
        #expect(await store.projectionStore.host(studio)?.connectivity == .disconnected)
    }
}

/// Watches the store's published snapshots for the one thing a graceful redial must never do:
/// publish the Mac with no rows between dropping and the fresh snapshot.
private actor GapWitness {
    private let host: String
    private(set) var sawEmptyRows = false

    init(host: String) { self.host = host }

    func observe(_ change: HydrangeaProjectionChange) {
        guard case .replaced(let snapshot) = change,
            let projection = snapshot.hosts.first(where: { $0.id == host })
        else { return }
        if projection.sessions.isEmpty { sawEmptyRows = true }
    }
}
