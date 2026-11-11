import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaMesh

/// Tenancy plan §3.5 rules 4 and 7: what each recipient may learn from a roster push.
@Suite struct MeshRosterFilterTests {
    private let granter = DeviceIdentity()

    private func member(_ kind: PeerKind, _ label: String) -> MeshMember {
        let identity = DeviceIdentity()
        return MeshMember(
            deviceID: kind == .iphone ? "iphone-\(label)" : identity.hostID, label: label,
            kind: kind, staticPublicKey: identity.staticPublicKey,
            pairedAt: Date(timeIntervalSince1970: 1_000))
    }

    private func guestMember(_ kind: PeerKind, _ label: String) throws -> MeshMember {
        let identity = DeviceIdentity()
        let grant = try GuestGrant.issue(
            to: identity.hostID, terms: GuestGrantTerms(grants: [.meshView], projects: ["all"]),
            revision: 1, grantedAtMilliseconds: 1_000, by: granter)
        return MeshMember(
            deviceID: identity.hostID, label: label, kind: kind,
            staticPublicKey: identity.staticPublicKey,
            pairedAt: Date(timeIntervalSince1970: 1_000), trust: .guest, grant: grant)
    }

    private func guestRecipient(_ grants: [DeviceGrant]) throws -> PairedDevice {
        let identity = DeviceIdentity()
        let grant = try GuestGrant.issue(
            to: identity.hostID, terms: GuestGrantTerms(grants: grants, projects: ["all"]),
            revision: 1, grantedAtMilliseconds: 1_000, by: granter)
        return PairedDevice(
            deviceID: identity.hostID, label: "Tool", staticPublicKey: identity.staticPublicKey,
            scope: grant.scopeFloor, pairedAt: Date(timeIntervalSince1970: 1_000),
            kind: .headless, trust: .guest, grant: grant)
    }

    private let memberRecipient = PairedDevice(
        deviceID: "peer", label: "Mac", staticPublicKey: Data(repeating: 1, count: 32),
        scope: .control, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac)

    private let tombstone = MeshTombstone(
        deviceID: "gone", revokedAt: Date(timeIntervalSince1970: 3_000))

    /// Rule 7: a recipient without `canHoldGuests` gets every member except the guests, and the
    /// tombstones; one with the bit, and every push with no guest, is passed through unchanged.
    @Test func filterWithholdsGuestsFromRecipientWithoutBit() throws {
        let mac = member(.mac, "A")
        let phone = member(.iphone, "P")
        let guest = try guestMember(.headless, "G")
        let push = MeshRosterPush(members: [mac, guest, phone], tombstones: [tombstone])

        let withheld = MeshRosterFilter.push(
            push, for: memberRecipient, recipientHoldsGuests: false)
        #expect(withheld.members.map(\.deviceID) == [mac.deviceID, phone.deviceID])
        #expect(withheld.tombstones == [tombstone])
        #expect(MeshRosterFilter.filtered(
            push, for: memberRecipient, recipientHoldsGuests: false).withheldGuests == 1)

        #expect(MeshRosterFilter.push(push, for: memberRecipient, recipientHoldsGuests: true)
            == push)
        // No guests: the very same push, for a holder, a non-holder, or an unknown recipient.
        let plain = MeshRosterPush(members: [mac, phone], tombstones: [tombstone])
        #expect(MeshRosterFilter.push(plain, for: memberRecipient, recipientHoldsGuests: false)
            == plain)
        #expect(MeshRosterFilter.push(plain, for: nil, recipientHoldsGuests: false) == plain)
    }

    /// A member pin projects to a roster entry with no `trust` or `grant` key, so a mesh with no
    /// guests encodes its rosters exactly as before the fields existed.
    @Test func memberProjectionEncodesWithoutGuestKeys() throws {
        let identity = DeviceIdentity()
        let pin = PairedDevice(
            deviceID: identity.hostID, label: "Mac", staticPublicKey: identity.staticPublicKey,
            scope: .control, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
            capabilities: .hostAndAgents)
        let legacy = MeshMember(
            deviceID: identity.hostID, label: "Mac", kind: .mac, capabilities: .hostAndAgents,
            staticPublicKey: identity.staticPublicKey,
            pairedAt: Date(timeIntervalSince1970: 1_000))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(MeshMember(pinned: pin)) == encoder.encode(legacy))
        #expect(try encoder.encode(pin).range(of: Data("\"trust\"".utf8)) == nil)
    }

    /// Rule 4: a guest sees member Macs only: no phones, `headless` or cloud members, no other
    /// guests and no tombstones.
    @Test func guestRecipientSeesMacsOnlyNoTombstones() throws {
        let mac = member(.mac, "A")
        let cloud = member(.cloud, "C")
        let phone = member(.iphone, "P")
        let headless = member(.headless, "H")
        let guestMac = try guestMember(.mac, "GM")
        let push = MeshRosterPush(
            members: [mac, cloud, phone, headless, guestMac], tombstones: [tombstone])

        let seen = MeshRosterFilter.push(
            push, for: try guestRecipient([.meshView, .meshDispatch]),
            recipientHoldsGuests: true)
        #expect(seen.members.map(\.deviceID) == [mac.deviceID])
        #expect(seen.tombstones.isEmpty)
    }

    /// Rule 4: a guest holding `mesh.runner` also sees cloud members.
    @Test func runnerGuestAlsoSeesCloud() throws {
        let mac = member(.mac, "A")
        let cloud = member(.cloud, "C")
        let phone = member(.iphone, "P")
        let guestCloud = try guestMember(.cloud, "GC")
        let push = MeshRosterPush(members: [mac, cloud, phone, guestCloud], tombstones: [tombstone])

        let seen = MeshRosterFilter.push(
            push, for: try guestRecipient([.meshRunner]), recipientHoldsGuests: true)
        #expect(seen.members.map(\.deviceID) == [mac.deviceID, cloud.deviceID])
        #expect(seen.tombstones.isEmpty)
    }
}
