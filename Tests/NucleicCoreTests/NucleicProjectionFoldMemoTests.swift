import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol
import NucleicProjection
import Testing
@testable import NucleicCore

/// The store's publish path carries `projectionEngine`'s fold memo from one publish to the next:
/// a burst that moves one peer re-folds that peer only, and what it publishes is still exactly
/// the unmemoized fold. The memo's own equality and bounds are pinned in `NucleicProjectionTests`.
@MainActor
@Suite("AppStore projection fold memo", .serialized, .isolatedContainerSettings)
struct AppStoreProjectionFoldMemoTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore() -> AppStore {
        let transcriptsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fold-memo-\(UUID().uuidString)", isDirectory: true)
        return AppStore(
            database: try! GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) }),
            transcriptsDir: transcriptsDir, now: { Date(timeIntervalSince1970: 1_700_000_000) }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
    }

    private func session(_ id: String, title: String = "peer chat") -> HydrangeaProtocol.SessionSummary {
        HydrangeaProtocol.SessionSummary(
            sessionID: SessionID(rawValue: id), projectID: "peer-project",
            projectName: "Peer Project", backend: .claudeCode, status: .running, title: title,
            branch: "nucleic/peer", lastSeq: 1, diffStat: nil, updatedAt: t0, createdAt: t0,
            appFacets: NucleicFacetCodec.setting(
                NucleicSessionFacet(orchestra: false), namespace: NucleicFacetNamespace.session))
    }

    /// A ready peer in the store with `count` sessions, connected the way a viewer connects one.
    private func connectPeer(
        _ store: AppStore, _ hostID: String, sessions count: Int
    ) async -> HydrangeaProjectionConnectionID {
        let connection = await store.projectionStore.connect(
            hostID: hostID, hostLabel: "Mac \(hostID)",
            capabilities: WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [],
                canServeTreeApprovals: true, canServeUnifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await store.projectionStore.setPeerFacets(
            NucleicFacetCodec.setting(
                NucleicPeerFacet(), namespace: NucleicFacetNamespace.projection),
            for: hostID, connection: connection)
        await store.projectionStore.replaceSessions(
            (0..<count).map { session("\(hostID)-\($0)") }, for: hostID, connection: connection)
        return connection
    }

    @Test("a publish after one peer moved re-folds that peer and reuses the rest")
    func publishReusesUnchangedPeers() async throws {
        let store = makeStore()
        let busy = await connectPeer(store, "peer-a", sessions: 5)
        _ = await connectPeer(store, "peer-b", sessions: 5)
        _ = await connectPeer(store, "peer-c", sessions: 5)

        await store.projectionPublish()
        let memo = store.projectionEngine.foldMemo
        let primed = memo.statistics
        #expect(memo.hostEntryCount >= 3)

        await store.projectionStore.upsertSession(
            session("peer-a-2", title: "renamed"), for: "peer-a", connection: busy)
        await store.projectionPublish()
        let after = memo.statistics
        #expect(after.hostFolds - primed.hostFolds == 1, "only peer-a should re-fold")
        #expect(after.hostReuses - primed.hostReuses >= 2)
        // peer-a re-decoded only the facet of the row that changed — and its title isn't a facet.
        #expect(after.facetMisses == primed.facetMisses)

        let reference = NucleicProjectionFold.fold(
            rows: await store.projectionStore.snapshot(),
            localHostID: store.projectionLocalHostID,
            overlays: store.projectionOverlaySnapshot(),
            workerTokenTallies: store.projectionWorkerTokenTallies())
        #expect(store.projection == reference)
        #expect(
            store.projection.sessionRow(
                .init(hostID: "peer-a", sessionID: SessionID(rawValue: "peer-a-2")))?.title
                == "renamed")
    }

    @Test("a forgotten peer leaves the memo")
    func forgottenPeerIsDropped() async throws {
        let store = makeStore()
        _ = await connectPeer(store, "peer-a", sessions: 3)
        _ = await connectPeer(store, "peer-b", sessions: 3)
        await store.projectionPublish()
        let memo = store.projectionEngine.foldMemo
        let before = memo.hostEntryCount

        await store.projectionStore.forget(hostID: "peer-b")
        await store.projectionPublish()
        #expect(memo.hostEntryCount == before - 1)
        #expect(!store.projection.hosts.contains { $0.id == "peer-b" })
    }
}
