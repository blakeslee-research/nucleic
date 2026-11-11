import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaMesh

/// Mesh "join": the roster-merge policy — auto-trust an introduced member, reject a forged
/// `(deviceID, key)` pair, never overwrite a pin from gossip, and honor the revocation-tombstone
/// ordering. Pure store-level, so these are hermetic.
@Suite struct MeshRosterMergeTests {
    private let selfID = "self-host-id"

    /// A self-consistent mac member (`deviceID == sha256(staticPublicKey)`), like a real host.
    private func macMember(
        label: String, pairedAt: Date, addresses: PeerAddresses? = nil
    ) -> (member: MeshMember, identity: DeviceIdentity) {
        let identity = DeviceIdentity()
        let member = MeshMember(
            deviceID: identity.hostID, label: label, kind: .mac, capabilities: .hostAndAgents,
            staticPublicKey: identity.staticPublicKey, addresses: addresses, pairedAt: pairedAt)
        return (member, identity)
    }

    @Test func autoPinsIntroducedMacMember() async throws {
        let store = InMemoryPairedDeviceStore()
        let (c, cIdentity) = macMember(
            label: "Mac C", pairedAt: Date(timeIntervalSince1970: 1_000),
            addresses: PeerAddresses(lanHint: "c.local:5000"))
        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [c]), into: store, selfDeviceID: selfID)

        #expect(changed)
        let pinned = await store.device(cIdentity.hostID)
        #expect(pinned?.kind == .mac)
        #expect(pinned?.scope == .control)
        #expect(pinned?.staticPublicKey == cIdentity.staticPublicKey)
        #expect(pinned?.pairedAt == Date(timeIntervalSince1970: 1_000))  // origin birth preserved
        #expect(pinned?.addresses?.lanHint == "c.local:5000")
    }

    /// A record whose `deviceID` isn't `sha256(staticPublicKey)` can't be a real mac identity —
    /// reject it, so a compromised member can't inject a mac with a key it controls.
    @Test func rejectsForgedMacMember() async throws {
        let store = InMemoryPairedDeviceStore()
        let forged = MeshMember(
            deviceID: "not-a-real-hash", label: "Evil", kind: .mac, capabilities: .hostAndAgents,
            staticPublicKey: Data(repeating: 0x09, count: 32), pairedAt: Date())
        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [forged]), into: store, selfDeviceID: selfID)
        #expect(changed == false)
        #expect(await store.device("not-a-real-hash") == nil)
    }

    /// A phone member (id isn't a key hash) is pinned without the hostID check — phones are visible
    /// members, and a Mac never dials them (`reconcile` filters on `canHost`).
    @Test func pinsPhoneMemberWithoutIntegrityCheck() async throws {
        let store = InMemoryPairedDeviceStore()
        let phone = MeshMember(
            deviceID: "iphone-abc", label: "iPhone", kind: .iphone,
            staticPublicKey: Data(repeating: 0x02, count: 32), pairedAt: Date())
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [phone]), into: store, selfDeviceID: selfID)
        #expect(await store.device("iphone-abc")?.kind == .iphone)
    }

    /// A key change from gossip must never overwrite an existing pin — a genuine rotation needs a
    /// fresh scan. Otherwise one bad push could lock you out of a peer forever.
    @Test func neverOverwritesExistingPinFromGossip() async throws {
        let store = InMemoryPairedDeviceStore()
        let (c, cIdentity) = macMember(label: "Mac C", pairedAt: Date(timeIntervalSince1970: 1_000))
        await store.upsert(PairedDevice(
            deviceID: cIdentity.hostID, label: "Mac C", staticPublicKey: cIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
            capabilities: .hostAndAgents))
        // Same deviceID, a *different* key — a forged rotation.
        let rotated = MeshMember(
            deviceID: cIdentity.hostID, label: "Hijack", kind: .mac, capabilities: .hostAndAgents,
            staticPublicKey: Data(repeating: 0xFF, count: 32), pairedAt: Date(timeIntervalSince1970: 2_000))
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [rotated]), into: store, selfDeviceID: selfID)
        // Pin unchanged; the hijack label didn't take either.
        #expect(await store.device(cIdentity.hostID)?.staticPublicKey == cIdentity.staticPublicKey)
        #expect(await store.device(cIdentity.hostID)?.label == "Mac C")
        _ = c
    }

    @Test func refreshesKnownMemberMetadata() async throws {
        let store = InMemoryPairedDeviceStore()
        let (c, cIdentity) = macMember(
            label: "New Name", pairedAt: Date(timeIntervalSince1970: 1_000),
            addresses: PeerAddresses(lanHint: "c.local:6000", updatedAt: Date(timeIntervalSince1970: 5_000)))
        await store.upsert(PairedDevice(
            deviceID: cIdentity.hostID, label: "Old Name", staticPublicKey: cIdentity.staticPublicKey,
            scope: .control, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
            capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "c.local:1", updatedAt: Date(timeIntervalSince1970: 1_000))))
        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [c]), into: store, selfDeviceID: selfID)
        #expect(changed)
        #expect(await store.device(cIdentity.hostID)?.label == "New Name")
        #expect(await store.device(cIdentity.hostID)?.addresses?.lanHint == "c.local:6000")
    }

    /// A tombstone suppresses a member whose membership predates the revocation — it stays dead and
    /// isn't re-pinned by a stale gossip.
    @Test func tombstoneDominatesStaleMember() async throws {
        let store = InMemoryPairedDeviceStore()
        let (c, cIdentity) = macMember(label: "Mac C", pairedAt: Date(timeIntervalSince1970: 1_000))
        let push = MeshRosterPush(
            members: [c],
            tombstones: [MeshTombstone(deviceID: cIdentity.hostID, revokedAt: Date(timeIntervalSince1970: 2_000))])
        _ = await MeshRosterMerge.apply(push, into: store, selfDeviceID: selfID)
        #expect(await store.device(cIdentity.hostID) == nil)
        #expect(await store.isTombstoned(cIdentity.hostID))
    }

    /// A deliberate re-join (member paired *after* the revocation) beats the tombstone and re-enters.
    @Test func rePairedMemberBeatsTombstone() async throws {
        let store = InMemoryPairedDeviceStore()
        let (c, cIdentity) = macMember(label: "Mac C", pairedAt: Date(timeIntervalSince1970: 3_000))
        let push = MeshRosterPush(
            members: [c],
            tombstones: [MeshTombstone(deviceID: cIdentity.hostID, revokedAt: Date(timeIntervalSince1970: 2_000))])
        _ = await MeshRosterMerge.apply(push, into: store, selfDeviceID: selfID)
        #expect(await store.device(cIdentity.hostID) != nil)
        #expect(await store.isTombstoned(cIdentity.hostID) == false)  // stale tombstone cleared
    }

    @Test func skipsSelfMemberAndSelfTombstone() async throws {
        let store = InMemoryPairedDeviceStore()
        let selfMember = MeshMember(
            deviceID: selfID, label: "Me", kind: .mac, capabilities: .hostAndAgents,
            staticPublicKey: Data(repeating: 0x03, count: 32), pairedAt: Date())
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(
                members: [selfMember],
                tombstones: [MeshTombstone(deviceID: selfID, revokedAt: Date())]),
            into: store, selfDeviceID: selfID)
        #expect(await store.device(selfID) == nil)
        #expect(await store.isTombstoned(selfID) == false)  // we never tombstone ourselves
    }

    /// Freshness bookkeeping alone — a `lastSeenAt` bump (every hello anywhere produces one) or an
    /// `addresses.updatedAt` restamp with identical dial fields — is persisted silently but reports
    /// NO change: counting it re-gossiped the roster mesh-wide per hello and echoed between members.
    @Test func freshnessOnlyUpdateIsPersistedButNotAChange() async throws {
        let store = InMemoryPairedDeviceStore()
        let identity = DeviceIdentity()
        await store.upsert(PairedDevice(
            deviceID: identity.hostID, label: "Mac C", staticPublicKey: identity.staticPublicKey,
            scope: .control, pairedAt: Date(timeIntervalSince1970: 1_000),
            lastSeenAt: Date(timeIntervalSince1970: 2_000), kind: .mac,
            capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "c.local:6000", updatedAt: Date(timeIntervalSince1970: 2_000))))
        let member = MeshMember(
            deviceID: identity.hostID, label: "Mac C", kind: .mac, capabilities: .hostAndAgents,
            staticPublicKey: identity.staticPublicKey,
            addresses: PeerAddresses(lanHint: "c.local:6000", updatedAt: Date(timeIntervalSince1970: 9_000)),
            pairedAt: Date(timeIntervalSince1970: 1_000),
            lastSeenAt: Date(timeIntervalSince1970: 9_000))
        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [member]), into: store, selfDeviceID: selfID)
        #expect(changed == false)
        // …but the freshness metadata still landed.
        #expect(await store.device(identity.hostID)?.lastSeenAt == Date(timeIntervalSince1970: 9_000))
    }

    /// Re-applying the same roster reports no change — the idempotence the gossip loop relies on to
    /// converge instead of ping-ponging.
    @Test func reMergeIsIdempotent() async throws {
        let store = InMemoryPairedDeviceStore()
        let (c, _) = macMember(label: "Mac C", pairedAt: Date(timeIntervalSince1970: 1_000))
        let push = MeshRosterPush(members: [c])
        #expect(await MeshRosterMerge.apply(push, into: store, selfDeviceID: selfID))
        #expect(await MeshRosterMerge.apply(push, into: store, selfDeviceID: selfID) == false)
    }
}

/// Tenancy plan §3.5: the guest rules of the roster merge. A guest never introduces; a gossiped
/// guest is pinned only under a grant a member Mac signed, at its floor; gossip never changes a
/// pinned guest's kind, trust or grant except by a newer signed revision; tombstones dominate.
@Suite struct MeshRosterGuestMergeTests {
    private let selfID = "self-host-id"

    /// A member Mac pinned in `store` with its signing key, advertising `canHoldGuests` or not.
    @discardableResult
    private func pinMemberMac(
        _ identity: DeviceIdentity, in store: InMemoryPairedDeviceStore,
        holdsGuests: Bool? = true
    ) async -> PairedDevice {
        let device = PairedDevice(
            deviceID: identity.hostID, label: "Mac", staticPublicKey: identity.staticPublicKey,
            signingPublicKey: identity.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 100), kind: .mac, capabilities: .hostAndAgents,
            wireObservation: PeerWireObservation(lastAdvertisedCanHoldGuests: holdsGuests))
        await store.upsert(device)
        return device
    }

    private func grant(
        for guest: DeviceIdentity, _ grants: [DeviceGrant], revision: UInt64 = 1,
        by granter: DeviceIdentity
    ) throws -> GuestGrant {
        try GuestGrant.issue(
            to: guest.hostID, terms: GuestGrantTerms(grants: grants, projects: ["all"]),
            revision: revision, grantedAtMilliseconds: 1_000 + revision, by: granter)
    }

    private func guestMember(
        _ guest: DeviceIdentity, kind: PeerKind = .headless, label: String = "Tool",
        trust: DeviceTrust? = .guest, grant: GuestGrant?,
        pairedAt: Date = Date(timeIntervalSince1970: 1_000)
    ) -> MeshMember {
        MeshMember(
            deviceID: guest.hostID, label: label, kind: kind,
            staticPublicKey: guest.staticPublicKey, pairedAt: pairedAt,
            trust: trust, grant: grant)
    }

    private func pinGuest(
        _ guest: DeviceIdentity, grant: GuestGrant?, in store: InMemoryPairedDeviceStore,
        kind: PeerKind = .headless
    ) async {
        await store.upsert(PairedDevice(
            deviceID: guest.hostID, label: "Tool", staticPublicKey: guest.staticPublicKey,
            scope: grant?.scopeFloor ?? .view, pairedAt: Date(timeIntervalSince1970: 1_000),
            kind: kind, trust: .guest, grant: grant))
    }

    /// Rule 1: a push from a guest neither introduces members nor applies tombstones.
    @Test func guestSenderRosterIsIgnored() async throws {
        let store = InMemoryPairedDeviceStore()
        let granter = DeviceIdentity()
        await pinMemberMac(granter, in: store)
        let guest = DeviceIdentity()
        await pinGuest(guest, grant: try grant(for: guest, [.meshView], by: granter), in: store)

        let introduced = DeviceIdentity()
        let push = MeshRosterPush(
            members: [MeshMember(
                deviceID: introduced.hostID, label: "Other Mac", kind: .mac,
                capabilities: .hostAndAgents, staticPublicKey: introduced.staticPublicKey,
                pairedAt: Date(timeIntervalSince1970: 2_000))],
            tombstones: [MeshTombstone(
                deviceID: granter.hostID, revokedAt: Date(timeIntervalSince1970: 5_000))])
        let changed = await MeshRosterMerge.apply(
            push, into: store, selfDeviceID: selfID, sender: guest.hostID)

        #expect(changed == false)
        #expect(await store.device(introduced.hostID) == nil)
        #expect(await store.device(granter.hostID) != nil)
        #expect(await store.isTombstoned(granter.hostID) == false)
    }

    /// Rule 3: a guest a member Mac introduces is pinned as a guest at its grant's floor.
    @Test func guestIntroducedByMemberMacIsPinnedAtFloorNotControl() async throws {
        let store = InMemoryPairedDeviceStore()
        let granter = DeviceIdentity()
        await pinMemberMac(granter, in: store)
        let guest = DeviceIdentity()
        let issued = try grant(for: guest, [.meshView], by: granter)

        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(guest, kind: .mac, grant: issued)]),
            into: store, selfDeviceID: selfID, sender: granter.hostID)

        #expect(changed)
        let pinned = try #require(await store.device(guest.hostID))
        #expect(pinned.isGuest)
        #expect(pinned.trust == .guest)
        #expect(pinned.grant == issued)
        #expect(pinned.scope == .view)
        #expect(pinned.mayOwnSessions == false)
    }

    /// Rule 3: a grant whose signature does not verify against the granter's pin is dropped.
    @Test func guestWithBadSignatureIsDropped() async throws {
        let store = InMemoryPairedDeviceStore()
        let granter = DeviceIdentity()
        await pinMemberMac(granter, in: store)
        let guest = DeviceIdentity()
        // Names the pinned granter, signed by somebody else.
        let forged = try GuestGrant(
            deviceID: guest.hostID, grants: [.meshDispatch], projects: ["all"], revision: 1,
            grantedBy: granter.hostID, grantedAtMilliseconds: 1_000
        ).signed(by: DeviceIdentity())
        let unsigned = GuestGrant(
            deviceID: guest.hostID, grants: [.meshDispatch], projects: ["all"], revision: 1,
            grantedBy: granter.hostID, grantedAtMilliseconds: 1_000)

        for bad in [forged, unsigned] {
            let changed = await MeshRosterMerge.apply(
                MeshRosterPush(members: [guestMember(guest, grant: bad)]),
                into: store, selfDeviceID: selfID, sender: granter.hostID)
            #expect(changed == false)
            #expect(await store.device(guest.hostID) == nil)
        }
        // A guest entry with no grant at all is dropped too.
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(guest, grant: nil)]),
            into: store, selfDeviceID: selfID, sender: granter.hostID)
        #expect(await store.device(guest.hostID) == nil)
    }

    /// Rule 3: the granter must be pinned here, as a member, of kind mac.
    @Test func grantFromNonMemberOrUnknownGranterIsDropped() async throws {
        let store = InMemoryPairedDeviceStore()
        let introducer = DeviceIdentity()
        await pinMemberMac(introducer, in: store)

        // Unknown granter.
        let stranger = DeviceIdentity()
        let guestA = DeviceIdentity()
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(
                guestA, grant: try grant(for: guestA, [.meshView], by: stranger))]),
            into: store, selfDeviceID: selfID, sender: introducer.hostID)
        #expect(await store.device(guestA.hostID) == nil)

        // A granter pinned as a guest (even one declaring mac).
        let guestGranter = DeviceIdentity()
        await store.upsert(PairedDevice(
            deviceID: guestGranter.hostID, label: "Guest Mac",
            staticPublicKey: guestGranter.staticPublicKey,
            signingPublicKey: guestGranter.signingPublicKey, scope: .view,
            pairedAt: Date(timeIntervalSince1970: 100), kind: .mac, trust: .guest,
            grant: try grant(for: guestGranter, [.meshView], by: introducer)))
        let guestB = DeviceIdentity()
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(
                guestB, grant: try grant(for: guestB, [.meshView], by: guestGranter))]),
            into: store, selfDeviceID: selfID, sender: introducer.hostID)
        #expect(await store.device(guestB.hostID) == nil)

        // A member granter that is not a Mac.
        let phoneGranter = DeviceIdentity()
        await store.upsert(PairedDevice(
            deviceID: phoneGranter.hostID, label: "iPhone",
            staticPublicKey: phoneGranter.staticPublicKey,
            signingPublicKey: phoneGranter.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 100), kind: .iphone))
        let guestC = DeviceIdentity()
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(
                guestC, grant: try grant(for: guestC, [.meshView], by: phoneGranter))]),
            into: store, selfDeviceID: selfID, sender: introducer.hostID)
        #expect(await store.device(guestC.hostID) == nil)

        // A grant naming a different device.
        let guestD = DeviceIdentity()
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(
                guestD, grant: try grant(for: guestA, [.meshView], by: introducer))]),
            into: store, selfDeviceID: selfID, sender: introducer.hostID)
        #expect(await store.device(guestD.hostID) == nil)
    }

    /// Rule 4: gossip refreshes a guest's label but never its kind, trust, scope or grant.
    @Test func gossipCannotChangeGuestKindTrustOrGrant() async throws {
        let store = InMemoryPairedDeviceStore()
        let granter = DeviceIdentity()
        await pinMemberMac(granter, in: store)
        let guest = DeviceIdentity()
        let original = try grant(for: guest, [.meshView], revision: 2, by: granter)
        await pinGuest(guest, grant: original, in: store)

        // Claims mac, drops the trust key, carries no grant.
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(
                guest, kind: .mac, label: "Renamed", trust: nil, grant: nil)]),
            into: store, selfDeviceID: selfID, sender: granter.hostID)
        // Same revision, wider terms, validly signed: not newer, so ignored.
        let sameRevision = try grant(
            for: guest, [.meshView, .meshRunner, .credentialsReceive], revision: 2, by: granter)
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(guest, kind: .cloud, grant: sameRevision)]),
            into: store, selfDeviceID: selfID, sender: granter.hostID)

        let pinned = try #require(await store.device(guest.hostID))
        #expect(pinned.label == "Tool")  // the second push restated the original label
        #expect(pinned.kind == .headless)
        #expect(pinned.trust == .guest)
        #expect(pinned.grant == original)
        #expect(pinned.scope == .view)
    }

    /// Rule 4: a strictly newer revision that verifies replaces the grant and its scope.
    @Test func higherRevisionReplacesGrant() async throws {
        let store = InMemoryPairedDeviceStore()
        let granter = DeviceIdentity()
        await pinMemberMac(granter, in: store)
        let guest = DeviceIdentity()
        await pinGuest(guest, grant: try grant(for: guest, [.meshView], by: granter), in: store)

        let newer = try grant(for: guest, [.meshView, .meshDispatch], revision: 2, by: granter)
        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(guest, grant: newer)]),
            into: store, selfDeviceID: selfID, sender: granter.hostID)

        #expect(changed)
        let pinned = try #require(await store.device(guest.hostID))
        #expect(pinned.grant == newer)
        #expect(pinned.scope == .control)
        #expect(pinned.trust == .guest)
    }

    /// Rule 4: an older revision changes nothing, even when it verifies.
    @Test func lowerRevisionIgnored() async throws {
        let store = InMemoryPairedDeviceStore()
        let granter = DeviceIdentity()
        await pinMemberMac(granter, in: store)
        let guest = DeviceIdentity()
        let current = try grant(for: guest, [.meshView], revision: 3, by: granter)
        await pinGuest(guest, grant: current, in: store)

        let older = try grant(for: guest, [.meshView, .meshDispatch], revision: 2, by: granter)
        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(guest, grant: older)]),
            into: store, selfDeviceID: selfID, sender: granter.hostID)

        #expect(changed == false)
        let pinned = try #require(await store.device(guest.hostID))
        #expect(pinned.grant == current)
        #expect(pinned.scope == .view)
    }

    /// Rule 6: a tombstone removes a pinned guest and keeps a re-gossiped one out.
    @Test func tombstoneDominatesGuest() async throws {
        let store = InMemoryPairedDeviceStore()
        let granter = DeviceIdentity()
        await pinMemberMac(granter, in: store)
        let guest = DeviceIdentity()
        let issued = try grant(for: guest, [.meshView], by: granter)
        await pinGuest(guest, grant: issued, in: store)

        let push = MeshRosterPush(
            members: [guestMember(guest, grant: issued)],
            tombstones: [MeshTombstone(
                deviceID: guest.hostID, revokedAt: Date(timeIntervalSince1970: 2_000))])
        _ = await MeshRosterMerge.apply(
            push, into: store, selfDeviceID: selfID, sender: granter.hostID)

        #expect(await store.device(guest.hostID) == nil)
        #expect(await store.isTombstoned(guest.hostID))
        // Re-gossiping the stale entry later does not bring it back.
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [guestMember(guest, grant: issued)]),
            into: store, selfDeviceID: selfID, sender: granter.hostID)
        #expect(await store.device(guest.hostID) == nil)
    }

    /// Rule 2: a `headless` device ID is a key hash, so a mismatched pair is forged.
    @Test func forgedHeadlessIdentityRejected() async throws {
        let store = InMemoryPairedDeviceStore()
        let sender = DeviceIdentity()
        await pinMemberMac(sender, in: store)
        let forged = MeshMember(
            deviceID: "not-a-real-hash", label: "Evil", kind: .headless,
            staticPublicKey: DeviceIdentity().staticPublicKey,
            pairedAt: Date(timeIntervalSince1970: 1_000))

        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [forged]), into: store, selfDeviceID: selfID,
            sender: sender.hostID)

        #expect(changed == false)
        #expect(await store.device("not-a-real-hash") == nil)
    }

    /// Rule 5: a sender without `canHoldGuests` may be relaying a guest it pinned as a member,
    /// so an unknown `headless` member from it is held as a grantless guest at view. From a
    /// sender with the bit, the same entry is a member, as today.
    @Test func headlessFromSenderWithoutCanHoldGuestsPinnedAsGrantlessGuest() async throws {
        let store = InMemoryPairedDeviceStore()
        let oldMac = DeviceIdentity()
        await pinMemberMac(oldMac, in: store, holdsGuests: nil)
        let headless = DeviceIdentity()
        let entry = MeshMember(
            deviceID: headless.hostID, label: "Box", kind: .headless,
            staticPublicKey: headless.staticPublicKey,
            pairedAt: Date(timeIntervalSince1970: 1_000))

        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [entry]), into: store, selfDeviceID: selfID,
            sender: oldMac.hostID)

        #expect(changed)
        let pinned = try #require(await store.device(headless.hostID))
        #expect(pinned.trust == .guest)
        #expect(pinned.grant == nil)
        #expect(pinned.scope == .view)
        #expect(pinned.kind == .headless)

        let other = InMemoryPairedDeviceStore()
        let newMac = DeviceIdentity()
        await pinMemberMac(newMac, in: other, holdsGuests: true)
        _ = await MeshRosterMerge.apply(
            MeshRosterPush(members: [entry]), into: other, selfDeviceID: selfID,
            sender: newMac.hostID)
        let member = try #require(await other.device(headless.hostID))
        #expect(member.isGuest == false)
        #expect(member.scope == .control)
    }
}
