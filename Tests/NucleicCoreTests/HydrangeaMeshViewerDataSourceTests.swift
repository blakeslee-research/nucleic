import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaTransfer

@testable import NucleicCore

/// Non-visual contract for the Mesh Viewer: every source/action the window reads is populated in
/// one fixture. The true SwiftUI rendering check remains an explicit manual follow-up.
@MainActor
@Suite(
    "Hydrangea Mesh Viewer data sources", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaMeshViewerDataSourceTests {
    @Test func allSixViewerSourcesAreNonVacuousAndMutationsHitTheSameSources() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let database = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database,
            worktrees: GitWorktreeManager(now: { tick }),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString)
                .appendingPathComponent("transcripts")),
            now: { tick }
        ) { _ in
            ScriptedBackend { emitter, _ in
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))

        let project = try #require(
            await store.addProject(name: "Viewer sentinel", rootPath: repo.root, defaultBranch: "main"))
        let sessionID = try await store.createSession(
            in: project,
            title: "Session sentinel",
            useWorktree: false,
            startRun: false,
            hydrangeaOriginDeviceID: "phone-sentinel")
        try await store.hydrangeaDispatchStore.enqueueMeshDispatch(MeshDispatchRecord(
            id: "queue-sentinel",
            projectID: project.id,
            message: "withheld body",
            model: nil,
            effort: nil,
            auto: nil,
            createdAt: tick))
        try await database.beginTransfer(SessionTransferLock(
            transferID: "transfer-sentinel",
            sessionID: sessionID,
            direction: .outbound,
            peerDeviceID: "peer-sentinel",
            state: .offering,
            createdAt: tick,
            updatedAt: tick))

        store.syncHostID = "self-sentinel"
        store.syncHostName = "This Mac"
        store.syncRunning = true
        store.syncActiveTransports = [.lan]
        store.runnerPresenceByHost["peer-sentinel"] = RunnerPresence(
            hostName: "Peer sentinel",
            kind: .mac,
            canRunAgents: true,
            acceptsMeshDispatch: true,
            activeSessionCount: 1,
            maxConcurrent: 4,
            backends: [],
            projects: [],
            canCreateProjects: true,
            updatedAt: tick)
        store.setMeshPeersForTesting([PeerClient.PeerPresence(
            deviceID: "peer-sentinel",
            label: "Peer sentinel",
            connected: true,
            transport: .lan,
            canReceiveSessionTransfer: true,
            canAcknowledgeDispatch: true)])
        store.pairedDevices = [PairedDevice(
            deviceID: "phone-sentinel",
            label: "Phone sentinel",
            staticPublicKey: Data(),
            pairedAt: tick,
            lastSeenAt: tick,
            kind: .iphone)]
        store.inboundConnectedDeviceIDs = ["phone-sentinel"]
        store.meshDiag(.peer, "event-sentinel")

        // These are the six distinct data-source groups consumed by HydrangeaMeshViewerView.
        let graph = store.meshGraph
        let events = store.meshDiagnostics.events
        let queue = await store.queuedMeshDispatchRecords()
        let sessions = await store.hydrangeaSessionDiagnostics()
        let transfers = await store.activeTransferDiagnostics()
        let health = (
            running: store.syncRunning,
            transports: store.syncActiveTransports.count,
            connectedPeers: store.meshPeers.filter(\.connected).count,
            connectedPhones: store.inboundConnectedDeviceIDs.count,
            queued: queue.count,
            moving: transfers.count,
            managed: sessions.count)

        #expect(graph.nodes.count == 3)
        #expect(graph.edges.count == 2)
        #expect(events.contains { $0.message == "event-sentinel" })
        #expect(queue.map(\.id) == ["queue-sentinel"])
        #expect(sessions.map(\.title) == ["Session sentinel"])
        #expect(transfers.map(\.transferID) == ["transfer-sentinel"])
        #expect(health.running)
        #expect(health.transports == 1)
        #expect(health.connectedPeers == 1)
        #expect(health.connectedPhones == 1)
        #expect(health.queued == 1 && health.moving == 1 && health.managed == 1)

        store.meshDiagnostics.clear()
        #expect(store.meshDiagnostics.events.isEmpty)
        #expect(store.meshDiagnostics.totalsByCategory[.peer] == 1)
        await store.removeQueuedMeshDispatch(id: "queue-sentinel")
        #expect(await store.queuedMeshDispatchRecords().isEmpty)
    }
}
