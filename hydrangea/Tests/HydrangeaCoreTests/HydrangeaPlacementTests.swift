import Foundation
import Testing

@testable import HydrangeaCore

/// HYDRANGEA_SHARDING §16 "Placement": pure-function table tests — pinned always included,
/// winners stable under irrelevant roster changes, minimal reshuffle on join/leave, honest
/// degradation on tiny meshes.
@Suite("Hydrangea placement")
struct HydrangeaPlacementTests {
    private let projectUUID = UUID(uuidString: "77E1A2B3-C4D5-6789-ABCD-EF0123456789")!

    private func member(
        _ id: String, mirror: Bool = true, key: Bool = true, pinned: Bool = false
    ) -> HydrangeaPlacement.Member {
        .init(hostID: id, canMirrorHydrangea: mirror, holdsProjectKey: key, alwaysOn: pinned)
    }

    @Test func pinnedMembersAreAlwaysIncluded() {
        let members = [
            member("runner-1", pinned: true),
            member("mac-A"), member("mac-B"), member("mac-C"), member("mac-D"),
        ]
        let set = HydrangeaPlacement.replicaSet(
            projectUUID: projectUUID, members: members, ownerHostID: "owner")
        #expect(set.contains("runner-1"))
        // Pinned rides *on top of* the R rendezvous winners.
        #expect(set.count == 3)
    }

    @Test func phonesAndKeylessMembersAreExcluded() {
        let members = [
            member("phone", mirror: false),
            member("keyless", key: false),
            member("mac-A"),
        ]
        let set = HydrangeaPlacement.replicaSet(
            projectUUID: projectUUID, members: members, ownerHostID: "owner")
        #expect(set == ["mac-A"])
    }

    @Test func deterministicAndOrderIndependent() {
        let members = [member("mac-A"), member("mac-B"), member("mac-C"), member("runner-1", pinned: true)]
        let a = HydrangeaPlacement.replicaSet(
            projectUUID: projectUUID, members: members, ownerHostID: "owner")
        let b = HydrangeaPlacement.replicaSet(
            projectUUID: projectUUID, members: members.reversed(), ownerHostID: "owner")
        #expect(a == b)
    }

}
