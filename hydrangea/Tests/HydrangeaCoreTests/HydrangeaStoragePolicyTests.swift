import Foundation
import Testing

@testable import HydrangeaCore

@Suite("Hydrangea storage policy")
struct HydrangeaStoragePolicyTests {
    private let projectUUID = UUID(uuidString: "A11CE000-1111-4222-8333-444455556666")!

    /// `pinned:` sets the member's always-on flag; `allCopies:` sets storage mode `.all`.
    private func advertisement(
        _ deviceID: String,
        mirror: Bool = true,
        pinned: Bool = false,
        allCopies: Bool = false,
        accepts: Bool = true,
        remaining: UInt64? = nil
    ) -> HydrangeaPlacementPeerAdvertisement {
        .init(
            deviceID: deviceID,
            canMirrorHydrangea: mirror,
            allCopies: allCopies,
            alwaysOn: pinned,
            acceptsNewPlacements: accepts,
            advertisedRemainingBytes: remaining)
    }

    @Test func admissionBooleanExcludesEveryMemberThatIsNotAllCopies() async throws {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "self")
        await policy.replaceRoster(
            .init(members: [
                advertisement("closed", accepts: false),
                advertisement("closed-always-on", pinned: true, accepts: false),
                advertisement("closed-all-copies", allCopies: true, accepts: false),
            ]),
            selfAdvertisement: advertisement("self"))

        let replicas = try #require(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))
        #expect(!replicas.contains("closed"))
        #expect(!replicas.contains("closed-always-on"))
        #expect(replicas.contains("closed-all-copies"))
    }

    @Test func unknownOwnerAndMissingRosterFailClosed() async {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "self")
        #expect(await policy.holdDecision(
            projectUUID: projectUUID, ownerDeviceID: "owner") == .unknown)
        #expect(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner") == nil)

        await policy.replaceRoster(
            .init(members: [advertisement("peer")]),
            selfAdvertisement: advertisement("self"))
        #expect(await policy.knownOwners(projectUUID: projectUUID).isEmpty)
        #expect(await policy.holdDecision(projectUUID: projectUUID) == .unknown)
        #expect(await policy.replicaSet(projectUUID: projectUUID) == nil)
    }

    @Test func projectLevelAnswersAggregateAllVerifiedOwners() async throws {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "self")
        await policy.replaceRoster(
            .init(members: [
                advertisement("owner-a"), advertisement("owner-b"),
            ]),
            selfAdvertisement: advertisement("self"))
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "owner-a")
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "owner-b")

        let a = try #require(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner-a"))
        let b = try #require(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner-b"))
        // Independence is the property, not `a != b`: on a small roster two writers can legitimately
        // rendezvous onto the same members, and asserting the outcome differs would only be testing
        // this particular hash. Assert instead that each lane is exactly the pure primitive applied
        // to its own `(projectUUID, ownerDeviceID)` — so neither computation can consume the other's
        // owner, whatever the sets happen to come out as.
        let members = ["owner-a", "owner-b", "self"].map {
            HydrangeaPlacement.Member(hostID: $0)
        }
        #expect(a == HydrangeaPlacement.replicaSet(
            projectUUID: projectUUID, members: members, ownerHostID: "owner-a"))
        #expect(b == HydrangeaPlacement.replicaSet(
            projectUUID: projectUUID, members: members, ownerHostID: "owner-b"))
        #expect(!a.contains("owner-a"))  // an owner is never a replica of its own lane
        #expect(!b.contains("owner-b"))
        #expect(await policy.knownOwners(projectUUID: projectUUID) == ["owner-a", "owner-b"])
        #expect(await policy.replicaSet(projectUUID: projectUUID) == a.union(b))
        #expect(await policy.holdDecision(projectUUID: projectUUID) == .replica)

        // Our own ownership does not cancel a replica obligation we still carry for someone else's
        // chain: the project stays a replica hold, not a freely owner-evictable one.
        #expect(try #require(await policy.replicaSet(projectUUID: projectUUID)).contains("self"))
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "self")
        #expect(await policy.holdDecision(projectUUID: projectUUID) == .replica)
    }

}
