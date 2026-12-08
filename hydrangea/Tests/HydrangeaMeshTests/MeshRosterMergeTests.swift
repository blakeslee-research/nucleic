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

    /// T3-10: only a member Mac introduces members, so the tests of the member rules name one as the
    /// sender. Pins a fresh member Mac in `store` and returns its device ID.
    private func pinMemberMac(in store: InMemoryPairedDeviceStore) async -> String {
        let identity = DeviceIdentity()
        await store.upsert(PairedDevice(
            deviceID: identity.hostID, label: "Introducer", staticPublicKey: identity.staticPublicKey,
            signingPublicKey: identity.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 100), kind: .mac, capabilities: .hostAndAgents,
            wireObservation: PeerWireObservation(lastAdvertisedCanHoldGuests: true)))
        return identity.hostID
    }

    @Test func autoPinsIntroducedMacMember() async throws {
        let store = InMemoryPairedDeviceStore()
        let sender = await pinMemberMac(in: store)
        let (c, cIdentity) = macMember(
            label: "Mac C", pairedAt: Date(timeIntervalSince1970: 1_000),
            addresses: PeerAddresses(lanHint: "c.local:5000"))
        let changed = await MeshRosterMerge.apply(
            MeshRosterPush(members: [c]), into: store, selfDeviceID: selfID, sender: sender)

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
    /// The tombstone is kept (T3, finding 2), so the revocation still reaches a member that missed it.
    @Test func rePairedMemberBeatsTombstone() async throws {
        let store = InMemoryPairedDeviceStore()
        let sender = await pinMemberMac(in: store)
        let (c, cIdentity) = macMember(label: "Mac C", pairedAt: Date(timeIntervalSince1970: 3_000))
        let push = MeshRosterPush(
            members: [c],
            tombstones: [MeshTombstone(deviceID: cIdentity.hostID, revokedAt: Date(timeIntervalSince1970: 2_000))])
        _ = await MeshRosterMerge.apply(push, into: store, selfDeviceID: selfID, sender: sender)
        #expect(await store.device(cIdentity.hostID) != nil)
        #expect(await store.device(cIdentity.hostID)?.isGuest == false)
        #expect(await store.isTombstoned(cIdentity.hostID))  // kept, and still gossiped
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

    // MARK: T3-9 (owner decision w): guest wins

    /// A member pin of any kind, with label and addresses, as a roster or pairing left it.
    private func pinMember(
        _ identity: DeviceIdentity, kind: PeerKind, in store: InMemoryPairedDeviceStore,
        pairedAt: Date = Date(timeIntervalSince1970: 1_000)
    ) async -> PairedDevice {
        let device = PairedDevice(
            deviceID: identity.hostID, label: "Pinned", staticPublicKey: identity.staticPublicKey,
            scope: .control, pushToken: "apns-token", pairedAt: pairedAt, kind: kind,
            capabilities: .hostAndAgents, addresses: PeerAddresses(lanHint: "old.local:1"))
        await store.upsert(device)
        return device
    }

    private func short(_ deviceID: String) -> String { String(deviceID.prefix(8)) }

    // MARK: T3-10 (owner decision x): only a member Mac introduces members

    /// From a member `cloud` sender, a member `headless` sender and a nil sender, an unknown `mac` entry is pinned as
    /// a grantless guest at `.view` (G13); from a member `mac` sender it is a member at control.
    @Test func onlyAMemberMacIntroducesMembers() async throws {
        let introduced = DeviceIdentity()
        let entry = MeshMember(
            deviceID: introduced.hostID, label: "New Mac", kind: .mac, capabilities: .hostAndAgents,
            staticPublicKey: introduced.staticPublicKey, pairedAt: Date(timeIntervalSince1970: 1_000))

        for senderKind in [PeerKind.cloud, PeerKind.headless] {
            let store = InMemoryPairedDeviceStore()
            let sender = DeviceIdentity()
            _ = await pinMember(sender, kind: senderKind, in: store)
            let changed = await MeshRosterMerge.apply(
                MeshRosterPush(members: [entry]), into: store, selfDeviceID: selfID,
                sender: sender.hostID)
            #expect(changed)
            let pinned = try #require(await store.device(introduced.hostID))
            #expect(pinned.isGuest)
            #expect(pinned.grant == nil)
            #expect(pinned.scope == .view)
            #expect(pinned.kind == .mac)
            #expect(MeshLifecycleLogLines.shared.lines(containing:
                "mesh: pinned \(short(introduced.hostID)) (mac) as grantless guest: introduced by "
                    + "\(short(sender.hostID)) (kind=\(senderKind.rawValue)), not a member mac"
            ).count == 1)
        }

        let unnamed = InMemoryPairedDeviceStore()
        #expect(await MeshRosterMerge.apply(
            MeshRosterPush(members: [entry]), into: unnamed, selfDeviceID: selfID))
        let fromNil = try #require(await unnamed.device(introduced.hostID))
        #expect(fromNil.isGuest)
        #expect(fromNil.scope == .view)

        let viaMac = InMemoryPairedDeviceStore()
        let mac = DeviceIdentity()
        await pinMemberMac(mac, in: viaMac)
        #expect(await MeshRosterMerge.apply(
            MeshRosterPush(members: [entry]), into: viaMac, selfDeviceID: selfID, sender: mac.hostID))
        let member = try #require(await viaMac.device(introduced.hostID))
        #expect(member.isGuest == false)
        #expect(member.scope == .control)
    }

}

/// The T3 review's roster findings, merged on real stores, one store per device, each roster built from the sending
/// device's own store as `SyncHostBridge.meshRoster()` builds it (members from `MeshMember(pinned:)`, every
/// tombstone). Finding 1 (a hold ends when a member Mac vouches, T3-13), finding 2 (a revocation separates trusts,
/// with the tombstone kept after a re-pairing), finding 3 (gossip never makes a pin a `mac`) and finding 7 (only a
/// member Mac renames a pin).
@Suite struct MeshRosterMergeReviewTests {
    /// One device: its identity and its own paired-device store.
    struct Node: Sendable {
        let name: String
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        var id: String { identity.hostID }
    }

    static func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

    static func short(_ deviceID: String) -> String { String(deviceID.prefix(8)) }

    /// Pins `node` in `holder`'s store as `kind`, with its signing key and the `canHoldGuests` bit a build of this
    /// wave advertises, unless told otherwise.
    static func pin(
        _ node: Node, in holder: Node, kind: PeerKind, pairedAt: Date = at(1_000),
        trust: DeviceTrust? = nil, grant: GuestGrant? = nil, scope: DeviceScope = .control,
        label: String? = nil, holdsGuests: Bool? = true
    ) async {
        await holder.store.upsert(PairedDevice(
            deviceID: node.id, label: label ?? node.name, staticPublicKey: node.identity.staticPublicKey,
            signingPublicKey: node.identity.signingPublicKey, scope: scope, pairedAt: pairedAt,
            kind: kind, capabilities: kind == .iphone ? .none : .hostAndAgents,
            wireObservation: PeerWireObservation(lastAdvertisedCanHoldGuests: holdsGuests),
            trust: trust, grant: grant))
    }

    /// The roster `node` gossips: its own store, as `meshRoster()` builds it.
    static func roster(of node: Node) async -> MeshRosterPush {
        MeshRosterPush(
            members: await node.store.all().map(MeshMember.init(pinned:)),
            tombstones: await node.store.tombstones())
    }

    /// `sender`'s roster merged at `receiver`, authenticated as `sender`.
    @discardableResult
    static func deliver(from sender: Node, to receiver: Node) async -> Bool {
        await MeshRosterMerge.apply(
            await roster(of: sender), into: receiver.store, selfDeviceID: receiver.id,
            sender: sender.id)
    }

    static func grant(
        _ grants: [DeviceGrant], projects: [String] = ["all"], to guest: Node, revision: UInt64,
        signedAt seconds: Double, by granter: Node
    ) throws -> GuestGrant {
        try GuestGrant.issue(
            to: guest.id, terms: GuestGrantTerms(grants: grants, projects: projects),
            revision: revision, grantedAtMilliseconds: UInt64(seconds * 1_000), by: granter.identity)
    }

    /// Two member Macs A and B that pin each other and a member runner R, which pins them back.
    static func macsAndRunner() async -> (a: Node, b: Node, r: Node) {
        let a = Node(name: "Mac A"), b = Node(name: "Mac B"), r = Node(name: "Runner")
        await pin(b, in: a, kind: .mac)
        await pin(r, in: a, kind: .cloud)
        await pin(a, in: b, kind: .mac)
        await pin(r, in: b, kind: .cloud)
        await pin(a, in: r, kind: .mac)
        await pin(b, in: r, kind: .mac)
        return (a, b, r)
    }

    // MARK: Finding 1 (T3-13): a hold ends when a member Mac vouches

    // MARK: Finding 3: gossip never makes a pin a `mac`

    // MARK: Finding 7: only a member Mac renames a pin

    // MARK: Finding 2: a revocation separates trusts

    /// Guest G holds a wide grant at r5 from A; B and L pin it. L goes offline. The user revokes G at A and re-pairs it
    /// narrowly (r1). L's stale roster changes nothing at A or B, a copy restated with a fresh `pairedAt` neither, and
    /// once B's roster reaches L, L itself holds the current grant (G1).
    @Test func revokedGrantDoesNotComeBackThroughAMacThatWasOffline() async throws {
        let (a, b, r) = await Self.macsAndRunner()
        let l = Node(name: "Mac L")
        for (holder, pinned) in [(a, l), (b, l), (l, a), (l, b)] {
            await Self.pin(pinned, in: holder, kind: .mac)
        }
        await Self.pin(l, in: r, kind: .mac)
        let g = Node(name: "Tool")
        let wide = try Self.grant(
            [.meshView, .meshDispatch], to: g, revision: 5, signedAt: 1_500, by: a)
        await Self.pin(g, in: a, kind: .headless, trust: .guest, grant: wide, scope: .control)
        for receiver in [b, l, r] { await Self.deliver(from: a, to: receiver) }
        #expect(await l.store.device(g.id)?.grant == wide)

        // L is offline from here. Revoke at A, gossip to B.
        await a.store.tombstone(MeshTombstone(deviceID: g.id, revokedAt: Self.at(2_000)))
        await Self.deliver(from: a, to: b)
        await Self.deliver(from: a, to: r)
        #expect(await b.store.device(g.id) == nil)
        // Re-paired at A, narrowly, as a fresh pairing does: revision 1.
        let narrow = try Self.grant(
            [.meshView], projects: ["project.one"], to: g, revision: 1, signedAt: 3_000, by: a)
        await Self.pin(
            g, in: a, kind: .headless, pairedAt: Self.at(2_990), trust: .guest, grant: narrow,
            scope: .view)
        #expect(await a.store.isTombstoned(g.id))  // kept by the re-pairing
        await Self.deliver(from: a, to: b)
        await Self.deliver(from: a, to: r)
        #expect(await b.store.device(g.id)?.grant == narrow)
        #expect(await b.store.isTombstoned(g.id))

        // L reconnects and gossips first: its r5 is dominated by the kept tombstone everywhere.
        await Self.deliver(from: l, to: b)
        await Self.deliver(from: l, to: a)
        #expect(await b.store.device(g.id)?.grant == narrow)
        #expect(await a.store.device(g.id)?.grant == narrow)
        // A sender restating r5 with a fresh, unsigned `pairedAt` does no better (rule 10): the grant's signed time
        // decides, and the drop is logged.
        let replay = MeshMember(
            deviceID: g.id, label: "Tool", kind: .headless,
            staticPublicKey: g.identity.staticPublicKey, pairedAt: Self.at(9_000),
            trust: .guest, grant: wide)
        for sender in [r, a] {
            _ = await MeshRosterMerge.apply(
                MeshRosterPush(members: [replay]), into: b.store, selfDeviceID: b.id,
                sender: sender.id)
        }
        #expect(await b.store.device(g.id)?.grant == narrow)
        #expect(await b.store.device(g.id)?.scope == .view)
        #expect(MeshLifecycleLogLines.shared.lines(containing:
            "mesh: dropped guest \(Self.short(g.id)) from \(Self.short(r.id)): grant signed before its "
                + "revocation").count == 1)

        // B's roster reaches L: the tombstone drops r5, and the current grant is pinned.
        #expect(await Self.deliver(from: b, to: l))
        let atL = try #require(await l.store.device(g.id))
        #expect(atL.grant == narrow)
        #expect(atL.scope == .view)
        #expect(await l.store.isTombstoned(g.id))
        // Converged.
        #expect(await Self.deliver(from: l, to: b) == false)
        #expect(await Self.deliver(from: b, to: l) == false)
    }

}
