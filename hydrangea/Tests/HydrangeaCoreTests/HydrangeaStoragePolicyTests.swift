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

    @Test func allCopiesMemberIsAlwaysInReplicaSet() async throws {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "runner")
        let selfAdvertisement = advertisement("runner", allCopies: true, accepts: false)
        await policy.replaceRoster(
            .init(members: [
                advertisement("owner"), advertisement("mac-a"), advertisement("mac-b"),
                advertisement("mac-c"),
            ]),
            selfAdvertisement: selfAdvertisement)

        let replicas = try #require(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))
        #expect(replicas.contains("runner"))
        #expect(await policy.holdDecision(
            projectUUID: projectUUID, ownerDeviceID: "owner") == .pinned)
    }

    /// §Placement: `eligible = canMirror ∧ (allCopies ∨ accepts)`. Always-on alone never readmits an
    /// Optimized member that is declining placements, so it is neither eligible nor pinned.
    @Test func alwaysOnDoesNotReadmitADecliningOptimizedMember() async throws {
        let declining = advertisement("runner", pinned: true, accepts: false)
        #expect(!declining.isPlacementEligible)
        #expect(!declining.isPinned)

        let policy = HydrangeaStoragePolicy(selfDeviceID: "runner")
        await policy.replaceRoster(
            .init(members: [
                advertisement("owner"), advertisement("mac-a"), advertisement("mac-b"),
            ]),
            selfAdvertisement: declining)

        let replicas = try #require(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))
        #expect(!replicas.contains("runner"))
        #expect(await policy.holdDecision(
            projectUUID: projectUUID, ownerDeviceID: "owner") == .notAssigned)
    }

    /// §Placement: `pinned = eligible ∧ (alwaysOn ∨ allCopies)`. An accepting always-on member is
    /// eligible and pinned; an accepting member without either flag is eligible but not pinned.
    @Test func pinningRequiresEligibilityAndAFlag() {
        #expect(advertisement("a", pinned: true).isPinned)
        #expect(advertisement("b", allCopies: true, accepts: false).isPinned)
        #expect(!advertisement("c").isPinned)
        #expect(advertisement("c").isPlacementEligible)
        #expect(!advertisement("d", mirror: false, allCopies: true).isPlacementEligible)
        #expect(!advertisement("d", mirror: false, allCopies: true).isPinned)
    }

    @Test func nonMirroringMemberIsExcluded() async throws {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "mac-a")
        await policy.replaceRoster(
            .init(members: [advertisement("phone", mirror: false, pinned: true)]),
            selfAdvertisement: advertisement("mac-a"))

        let replicas = try #require(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))
        #expect(!replicas.contains("phone"))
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

    @Test func remainingByteBucketsNeverChangePlacementOrDigest() async throws {
        let low = [
            advertisement("mac-a", remaining: 0),
            advertisement("mac-b", remaining: 1),
            advertisement("mac-c", remaining: 2),
            advertisement("mac-d", remaining: 3),
        ]
        let high = [
            advertisement("mac-a", remaining: .max),
            advertisement("mac-b", remaining: 900_000_000),
            advertisement("mac-c", remaining: 800_000_000),
            advertisement("mac-d", remaining: 700_000_000),
        ]
        let lowSnapshot = HydrangeaPlacementRosterSnapshot(members: low)
        let highSnapshot = HydrangeaPlacementRosterSnapshot(members: high)
        #expect(lowSnapshot.rosterDigest == highSnapshot.rosterDigest)

        let policy = HydrangeaStoragePolicy(selfDeviceID: "self")
        let selfLow = advertisement("self", remaining: 4)
        await policy.replaceRoster(lowSnapshot, selfAdvertisement: selfLow)
        let before = try #require(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))
        await policy.replaceRoster(
            highSnapshot,
            selfAdvertisement: advertisement("self", remaining: .max))
        let after = try #require(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))

        #expect(before == after)
    }

    @Test func ownerIsExcludedFromItsOwnSet() async throws {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "owner")
        await policy.replaceRoster(
            .init(members: [advertisement("mac-a"), advertisement("mac-b")]),
            selfAdvertisement: advertisement("owner", pinned: true))

        let replicas = try #require(await policy.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))
        #expect(!replicas.contains("owner"))
        #expect(await policy.holdDecision(
            projectUUID: projectUUID, ownerDeviceID: "owner") == .owner)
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

    @Test func anUnverifiedEmptyOwnerCannotCreateAPlacementLane() async {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "self")
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "")
        #expect(await policy.knownOwners(projectUUID: projectUUID).isEmpty)
        #expect(await policy.replicaSet(projectUUID: projectUUID) == nil)
    }

    @Test func soleOwnershipIsAnOwnerHold() async {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "self")
        await policy.replaceRoster(
            .init(members: [advertisement("peer-a"), advertisement("peer-b")]),
            selfAdvertisement: advertisement("self"))
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "self")

        #expect(await policy.holdDecision(projectUUID: projectUUID) == .owner)
    }

    /// An absent roster cannot be answered even for a project we own: unknown outranks ownership.
    @Test func ownershipWithoutARosterIsUnknown() async {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "self")
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "self")

        #expect(await policy.holdDecision(projectUUID: projectUUID) == .unknown)
        #expect(await policy.replicaSet(projectUUID: projectUUID) == nil)
    }

    @Test func pinnedProjectDecisionRequiresEveryKnownOwner() async {
        let policy = HydrangeaStoragePolicy(selfDeviceID: "self")
        await policy.replaceRoster(
            .init(members: [advertisement("owner-a"), advertisement("owner-b")]),
            selfAdvertisement: advertisement("self", allCopies: true, accepts: false))
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "owner-a")
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "owner-b")

        #expect(await policy.holdDecision(projectUUID: projectUUID) == .pinned)
    }

    @Test func rosterOrderDoesNotChangeDigestOrReplicaSet() async throws {
        let members = [
            advertisement("mac-c"), advertisement("mac-a"), advertisement("mac-b"),
            advertisement("runner", pinned: true, accepts: false),
        ]
        let ordered = HydrangeaPlacementRosterSnapshot(members: members)
        let reversed = HydrangeaPlacementRosterSnapshot(members: members.reversed())
        #expect(ordered.rosterDigest == reversed.rosterDigest)

        let first = HydrangeaStoragePolicy(selfDeviceID: "self")
        let second = HydrangeaStoragePolicy(selfDeviceID: "self")
        let selfAdvertisement = advertisement("self")
        await first.replaceRoster(ordered, selfAdvertisement: selfAdvertisement)
        await second.replaceRoster(reversed, selfAdvertisement: selfAdvertisement)
        #expect(try #require(await first.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))
            == #require(await second.replicaSet(
                projectUUID: projectUUID, ownerDeviceID: "owner")))
    }

    @Test func currentAdvertisementsErasePriorPolicyHistory() async throws {
        let currentMembers = [
            advertisement("mac-a", accepts: false),
            advertisement("mac-b"),
            advertisement("runner", pinned: true, accepts: false),
        ]
        let experienced = HydrangeaStoragePolicy(selfDeviceID: "self")
        await experienced.replaceRoster(
            .init(members: [advertisement("departed", pinned: true)]),
            selfAdvertisement: advertisement("self", accepts: false))
        await experienced.noteVerifiedOwner(projectUUID: UUID(), ownerDeviceID: "old-owner")
        await experienced.replaceRoster(
            .init(members: currentMembers),
            selfAdvertisement: advertisement("self"))

        let fresh = HydrangeaStoragePolicy(selfDeviceID: "self")
        await fresh.replaceRoster(
            .init(members: currentMembers.reversed()),
            selfAdvertisement: advertisement("self"))

        let experiencedSet = try #require(await experienced.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))
        let freshSet = try #require(await fresh.replicaSet(
            projectUUID: projectUUID, ownerDeviceID: "owner"))
        #expect(experiencedSet == freshSet)
        #expect(await experienced.currentRosterDigest() == fresh.currentRosterDigest())
    }

    @Test("Unresolved self fails closed and resolves later without rebuilding the policy")
    func unresolvedSelfFailsClosedUntilResolved() async throws {
        final class Resolver: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?
            func resolve() -> String? { lock.withLock { value } }
            func install(_ id: String) { lock.withLock { value = id } }
        }
        let resolver = Resolver()
        let policy = HydrangeaStoragePolicy(resolvingSelfDeviceID: { resolver.resolve() })
        await policy.replaceRoster(
            .init(members: [advertisement("owner"), advertisement("mac-a")]),
            selfAdvertisement: advertisement("runner"))
        await policy.noteVerifiedOwner(projectUUID: projectUUID, ownerDeviceID: "owner")

        // Identity unknown: every self-relative answer is the fail-closed one, and none traps.
        #expect(await policy.holdDecision(projectUUID: projectUUID) == .unknown)
        #expect(await policy.holdDecision(
            projectUUID: projectUUID, ownerDeviceID: "owner") == .unknown)
        // Replica sets are owner-relative, not self-relative, so they still answer.
        #expect(await policy.replicaSet(projectUUID: projectUUID) != nil)

        resolver.install("owner")
        #expect(await policy.holdDecision(projectUUID: projectUUID) == .owner)
        #expect(await policy.holdDecision(
            projectUUID: projectUUID, ownerDeviceID: "owner") == .owner)
    }
}
