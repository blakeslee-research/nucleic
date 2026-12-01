import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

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

    // MARK: T3, owner decision s: the filter is keyed on `canEnforceGuests`

    /// A recipient that holds guests (`canHoldGuests`, a 1042 Mac) but does not advertise `canEnforceGuests` gets no
    /// guest (G5); one that enforces gets the push unchanged.
    @Test func outboundWithholdsGuestsFromARecipientThatDoesNotEnforce() throws {
        let mac = member(.mac, "A")
        let guest = try guestMember(.headless, "G")
        let push = MeshRosterPush(members: [mac, guest], tombstones: [tombstone])
        let recipientID = DeviceIdentity().hostID

        let withheld = MeshRosterFilter.outbound(
            push, to: recipientID, recipient: memberRecipient, recipientEnforcesGuests: false)
        #expect(withheld.members.map(\.deviceID) == [mac.deviceID])
        #expect(withheld.tombstones == [tombstone])
        #expect(MeshLifecycleLogLines.shared.lines(containing:
            "mesh: roster to \(recipientID.prefix(8)) withheld 1 guest member(s): "
                + "peer lacks canEnforceGuests").count == 1)

        #expect(MeshRosterFilter.outbound(
            push, to: recipientID, recipient: memberRecipient, recipientEnforcesGuests: true) == push)
    }

    private static func isRoster(_ event: SyncClient.Event) -> Bool {
        if case .meshRoster = event { return true } else { return false }
    }

    /// A T3 host pushing to a client: the roster after the `Welcome` names the guest only to a client whose `Hello`
    /// advertised `canEnforceGuests`; a client with `canHoldGuests` alone gets none (G5).
    @Test func hostWithholdsGuestsFromAClientWithoutTheBit() async throws {
        let macEntry = member(.mac, "A")
        let guest = try guestMember(.headless, "G")
        let bridge = FakeSyncBridge(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true,
            canHoldGuests: true, canEnforceGuests: true))
        await bridge.setRosterToServe(MeshRosterPush(members: [macEntry, guest]))
        let hostIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)

        func rosterSeen(enforces: Bool) async throws -> (deviceID: String, roster: MeshRosterPush?) {
            let device = DeviceIdentity()
            await store.upsert(PairedDevice(
                deviceID: device.hostID, label: "Mac", staticPublicKey: device.staticPublicKey,
                scope: .control, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
                capabilities: .hostAndAgents))
            let (clientChannel, serverChannel) = MemoryChannel.pair()
            listener.push(serverChannel)
            let client = SyncClient(
                channel: clientChannel, identity: device,
                hostStaticKey: hostIdentity.staticPublicKey, mode: .reconnect,
                deviceID: device.hostID, deviceLabel: "Mac", deviceKind: PeerKind.mac.rawValue,
                clientCaps: WireClientCapabilities(
                    mesh: 1, canHost: true, canRunAgents: true, canSyncRoster: true,
                    canHoldGuests: true, canEnforceGuests: enforces))
            let recorder = EventRecorder()
            await recorder.consume(client.start())
            let event = await recorder.waitFor { MeshRosterFilterTests.isRoster($0) }
            await client.disconnect()
            guard case .meshRoster(let roster) = event else { return (device.hostID, nil) }
            return (device.hostID, roster)
        }

        let old = try await rosterSeen(enforces: false)
        #expect(old.roster?.members.map(\.deviceID) == [macEntry.deviceID])
        #expect(MeshLifecycleLogLines.shared.lines(containing:
            "mesh: roster to \(old.deviceID.prefix(8)) withheld 1 guest member(s): "
                + "peer lacks canEnforceGuests").count == 1)

        let current = try await rosterSeen(enforces: true)
        #expect(current.roster?.members.map(\.deviceID) == [macEntry.deviceID, guest.deviceID])
        await host.stop()
    }

    /// The reverse: a T3 node dialing a host whose `Welcome` lacks `canEnforceGuests` (a 1042 Mac) pushes it a roster
    /// with no guest (G5); a host that advertises the bit receives the guest.
    @Test func dialerWithholdsGuestsFromAHostWithoutTheBit() async throws {
        func receivedRoster(hostEnforces: Bool) async throws -> (hostID: String, roster: MeshRosterPush?) {
            let bridge = FakeSyncBridge(capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true,
                canHoldGuests: true, canEnforceGuests: hostEnforces))
            let hostIdentity = DeviceIdentity()
            let hostStore = InMemoryPairedDeviceStore()
            let host = SyncHost(identity: hostIdentity, bridge: bridge, store: hostStore)
            let listener = ManualListener()
            try await host.start(listener: listener)

            let me = DeviceIdentity()
            await hostStore.upsert(PairedDevice(
                deviceID: me.hostID, label: "Dialer", staticPublicKey: me.staticPublicKey,
                scope: .control, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
                capabilities: .hostAndAgents))
            let guestIdentity = DeviceIdentity()
            let grant = try GuestGrant.issue(
                to: guestIdentity.hostID,
                terms: GuestGrantTerms(grants: [.meshView], projects: ["all"]),
                revision: 1, grantedAtMilliseconds: 1_000, by: me)
            let myStore = InMemoryPairedDeviceStore(seed: [
                PairedDevice(
                    deviceID: hostIdentity.hostID, label: "Host",
                    staticPublicKey: hostIdentity.staticPublicKey, scope: .control,
                    pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
                    capabilities: .hostAndAgents, addresses: PeerAddresses(lanHint: "host.local:41000")),
                PairedDevice(
                    deviceID: guestIdentity.hostID, label: "Agent",
                    staticPublicKey: guestIdentity.staticPublicKey, scope: .view,
                    pairedAt: Date(timeIntervalSince1970: 1_000), kind: .headless,
                    trust: .guest, grant: grant),
            ])
            let dialer = LoopbackPeerDialer()
            dialer.route(host: "host.local", to: listener)
            let client = PeerClient(
                identity: me, store: myStore, dialer: dialer,
                config: PeerClient.Config(
                    deviceID: me.hostID, deviceLabel: "Dialer",
                    maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                    directEnabled: false))
            _ = await client.start()
            let rosters = await poll { await bridge.receivedRosters.map { $0.push } }
            await client.stop()
            await host.stop()
            return (hostIdentity.hostID, rosters.first)
        }

        let old = try await receivedRoster(hostEnforces: false)
        let oldMembers = old.roster?.members.map(\.kind) ?? []
        #expect(!oldMembers.isEmpty)
        #expect(old.roster?.members.contains { DeviceTrust.resolved($0.trust).isGuest } == false)
        #expect(MeshLifecycleLogLines.shared.lines(containing:
            "mesh: roster to \(old.hostID.prefix(8)) withheld 1 guest member(s): "
                + "peer lacks canEnforceGuests").count == 1)

        let current = try await receivedRoster(hostEnforces: true)
        #expect(current.roster?.members.contains { DeviceTrust.resolved($0.trust).isGuest } == true)
    }
}
