import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
@testable import HydrangeaNode

@Suite("HydrangeaNode storage advertisements")
struct HydrangeaNodeStorageAdvertisementTests {
    @Test("Peer storage posture maps conservatively into placement")
    func peerAdvertisementMapping() {
        let absent = MeshPeer(
            deviceID: "cloud-without-advertisement",
            label: "Always-on cloud",
            kind: .cloud,
            connected: true)
            .hydrangeaPlacementAdvertisement
        #expect(!absent.canMirrorHydrangea)
        #expect(!absent.allCopies)
        #expect(!absent.alwaysOn)
        #expect(!absent.isPlacementEligible)
        #expect(!absent.isPinned)
        #expect(!absent.acceptsNewPlacements)
        expectEqual(absent.advertisedRemainingBytes, nil)

        let all = MeshPeer(
            deviceID: "all-peer",
            label: "All Copies",
            kind: .mac,
            connected: true,
            hydrangeaStorage: WireHydrangeaStoragePresence(
                hydrangeaStorageMode: .all,
                hydrangeaRemainingBudgetBytes: 512 * 1_048_576,
                hydrangeaAcceptsNewPlacements: false,
                hydrangeaAlwaysOn: false))
            .hydrangeaPlacementAdvertisement
        #expect(all.canMirrorHydrangea)
        #expect(all.allCopies)
        #expect(!all.alwaysOn)
        // Storage mode `.all` holds everything unconditionally, so a declining `.all` peer stays
        // eligible and pinned.
        #expect(all.isPlacementEligible)
        #expect(all.isPinned)
        #expect(!all.acceptsNewPlacements)

        let alwaysOnDeclining = MeshPeer(
            deviceID: "always-on-optimize-peer",
            label: "Always-on Optimized",
            kind: .mac,
            connected: true,
            hydrangeaStorage: WireHydrangeaStoragePresence(
                hydrangeaStorageMode: .optimize,
                hydrangeaRemainingBudgetBytes: 0,
                hydrangeaAcceptsNewPlacements: false,
                hydrangeaAlwaysOn: true))
            .hydrangeaPlacementAdvertisement
        #expect(alwaysOnDeclining.canMirrorHydrangea)
        #expect(alwaysOnDeclining.alwaysOn)
        // Always-on alone never readmits an Optimized peer that is declining placements.
        #expect(!alwaysOnDeclining.isPlacementEligible)
        #expect(!alwaysOnDeclining.isPinned)

        let optimize = MeshPeer(
            deviceID: "optimize-peer",
            label: "Optimized",
            kind: .mac,
            connected: true,
            hydrangeaStorage: WireHydrangeaStoragePresence(
                hydrangeaStorageMode: .optimize,
                hydrangeaRemainingBudgetBytes: 768 * 1_048_576,
                hydrangeaAcceptsNewPlacements: true,
                hydrangeaAlwaysOn: false))
            .hydrangeaPlacementAdvertisement
        #expect(optimize.canMirrorHydrangea)
        #expect(optimize.isPlacementEligible)
        #expect(!optimize.isPinned)
        #expect(optimize.acceptsNewPlacements)
        expectEqual(optimize.advertisedRemainingBytes, 768 * 1_048_576)
    }

    @Test("Presence delivers the placement roster before replication reconcile")
    func rosterPrecedesReconcileAndCarriesConnectivity() async throws {
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(ownerDeviceID: provider)
        }
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])

        await node.start()
        await runtime.clientCommitSignal.waitUntilCount()
        runtime.client(generation: 1).emitPresence([
            PeerClient.PeerPresence(
                deviceID: "peer-a",
                label: "Peer A",
                connected: true,
                transport: .lan,
                hydrangeaStorage: WireHydrangeaStoragePresence(
                    hydrangeaStorageMode: .all,
                    hydrangeaRemainingBudgetBytes: 1_073_741_824,
                    hydrangeaAcceptsNewPlacements: true,
                    hydrangeaAlwaysOn: false)),
            PeerClient.PeerPresence(
                deviceID: "peer-b",
                label: "Peer B",
                connected: false),
        ])
        var delivered = false
        for _ in 0..<10_000 {
            let connections = await durability.recordedPeerConnectionUpdates().last
            let events = Array(await durability.recordedStorageLifecycleEvents().suffix(3))
            if connections == ["peer-a": true, "peer-b": false],
               events == ["roster", "connections", "reconcile"]
            {
                delivered = true
                break
            }
            await Task.yield()
        }
        try #require(delivered)

        let roster = try #require(await durability.recordedPlacementRosters().last)
        #expect(roster.members.map(\.deviceID) == ["peer-a", "peer-b"])
        #expect(roster.members[0].isPinned)
        #expect(!roster.members[1].canMirrorHydrangea)
        #expect(await durability.recordedPeerConnectionUpdates().last
            == ["peer-a": true, "peer-b": false])
        #expect(Array(await durability.recordedStorageLifecycleEvents().suffix(3))
            == ["roster", "connections", "reconcile"])

        await node.stop()
    }

    @MainActor
    @Test("Producer batch budget checks publish only changed tuples")
    func advertisementHookDeduplicatesTuple() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-advertisement-hook-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let usage = StorageAdvertisementUsageProbe(total: 0, counted: 0)
        let recorder = StorageAdvertisementRecorder()
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root,
            ownerDeviceID: { "self" },
            usageProvider: { await usage.read() },
            volumeFreeProvider: { 4 * 1_073_741_824 })
        service.advertisementDidChange = { advertisement in
            await recorder.record(advertisement)
        }

        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize,
            capBytes: 2 * 1_073_741_824,
            snapshotSeconds: 20,
            revision: 1))
        await service.tick(sessions: [], projects: [], now: .distantPast)
        #expect(await recorder.snapshot().count == 1)

        await usage.set(total: 1, counted: 1)
        await service.tick(sessions: [], projects: [], now: .distantPast)
        await service.tick(sessions: [], projects: [], now: .distantPast)
        let advertisements = await recorder.snapshot()
        #expect(advertisements.count == 2)
        expectNotEqual(
            advertisements[0].advertisedRemainingBytes, advertisements[1].advertisedRemainingBytes)
    }

    @Test("Server provider and change publisher follow the committed generation")
    func serverAdvertisementLifecycle() async throws {
        let initial = HydrangeaStorageAdvertisement(
            role: .all,
            advertisedRemainingBytes: 2 * 1_073_741_824,
            acceptsNewPlacements: true,
            alwaysOn: true)
        let provider = HydrangeaOwnerDeviceIDProvider()
        let durability = await MainActor.run {
            NodeTestDurabilityRuntime(
                ownerDeviceID: provider,
                storageAdvertisement: initial)
        }
        let runtime = NodeTestRuntime(
            durabilityRuntimeFactory: HydrangeaDurabilityRuntimeFactory { _, _, _ in durability },
            ownerDeviceIDProvider: provider)
        let node = runtime.makeNode(enabled: [.lan])

        await node.start()
        let bridge = runtime.bridge(generation: 1)
        #expect(await durability.hasAdvertisementChangeHook())
        #expect(await bridge.capabilities.hydrangeaStorage == WireHydrangeaStoragePresence(
            hydrangeaStorageMode: .all,
            hydrangeaRemainingBudgetBytes: 2 * 1_073_741_824,
            hydrangeaAcceptsNewPlacements: true,
            hydrangeaAlwaysOn: true))

        await durability.emitStorageAdvertisement(HydrangeaStorageAdvertisement(
            role: .optimize,
            advertisedRemainingBytes: 768 * 1_048_576,
            acceptsNewPlacements: false,
            alwaysOn: false))
        #expect(runtime.nodeBroadcastCount(generation: 1) == 1)

        await node.stop()
        #expect(!(await durability.hasAdvertisementChangeHook()))
    }

    @MainActor
    @Test("Connectivity forwarding reaches the active coordinator")
    func coordinatorReceivesConnectionChanges() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-peer-connectivity-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let projectUUID = UUID()
        let head = storageAdvertisementTestHead(projectUUID: projectUUID)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" })
        service.activateReplication(transport: HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { peer, _ in peer == "peer" ? [head] : nil },
            fetchManifests: { _, _, _ in [:] },
            fetchShards: { _, _, _ in [:] }))

        await service.updatePeerConnections(["peer": false])
        #expect(await service.confirmedHolders(
            projectUUID: projectUUID,
            heads: [head.key: head],
            among: ["peer"]).isEmpty)

        await service.updatePeerConnections(["peer": true])
        #expect(await service.confirmedHolders(
            projectUUID: projectUUID,
            heads: [head.key: head],
            among: ["peer"]) == ["peer"])
    }
}

private actor StorageAdvertisementUsageProbe {
    private var total: UInt64
    private var counted: UInt64

    init(total: UInt64, counted: UInt64) {
        self.total = total
        self.counted = counted
    }

    func read() -> (total: UInt64, counted: UInt64) { (total, counted) }

    func set(total: UInt64, counted: UInt64) {
        self.total = total
        self.counted = counted
    }
}

private actor StorageAdvertisementRecorder {
    private var advertisements: [HydrangeaStorageAdvertisement] = []

    func record(_ advertisement: HydrangeaStorageAdvertisement) {
        advertisements.append(advertisement)
    }

    func snapshot() -> [HydrangeaStorageAdvertisement] { advertisements }
}

private func storageAdvertisementTestHead(projectUUID: UUID) -> HydrangeaHead {
    HydrangeaHead(
        key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .history),
        manifestID: "storage-advertisement-manifest",
        ownerGeneration: 1,
        snapshotSeq: 1)
}
