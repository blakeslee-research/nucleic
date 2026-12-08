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

}

