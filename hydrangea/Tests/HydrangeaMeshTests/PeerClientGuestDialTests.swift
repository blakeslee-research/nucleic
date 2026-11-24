import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Tenancy plan §7.1, table F (F8): a node never dials a guest pin, whatever kind it declares and whatever capabilities
/// it was pinned with (`PeerClient.isDialable`, G4); and should a dialed session reach the welcome of a host pinned as a
/// guest, it is closed before any other arm acts on what that host sends (the `.ready` backstop). A real `PeerClient`
/// against real `SyncHost`s over in-memory pipes.
@Suite struct PeerClientGuestDialTests {
    /// One host end: a `SyncHost` behind a listener the loopback dialer routes to.
    private struct HostEnd {
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host: SyncHost

        init(bridge: any SyncHostBridge) async throws {
            host = SyncHost(identity: identity, bridge: bridge, store: store)
            try await host.start(listener: listener)
        }

        /// Pins the dialing device here as a member Mac, so its reconnect is accepted.
        func admit(_ dialer: DeviceIdentity) async {
            await store.upsert(PairedDevice(
                deviceID: dialer.hostID, label: "Dialer", staticPublicKey: dialer.staticPublicKey,
                signingPublicKey: dialer.signingPublicKey, scope: .control,
                pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
                capabilities: .hostAndAgents))
        }

        /// This host as the dialing node pins it: a dialable Mac at `lanHost`, member or guest.
        func pin(lanHost: String, trust: DeviceTrust? = nil) -> PairedDevice {
            PairedDevice(
                deviceID: identity.hostID, label: "Host \(lanHost)",
                staticPublicKey: identity.staticPublicKey,
                signingPublicKey: identity.signingPublicKey, scope: .control,
                pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
                capabilities: .hostAndAgents,
                addresses: PeerAddresses(lanHint: "\(lanHost):41000"), trust: trust)
        }
    }

    private func makePeerClient(
        identity: DeviceIdentity, store: any PairedDeviceStore, dialer: any PeerDialer
    ) -> PeerClient {
        PeerClient(
            identity: identity, store: store, dialer: dialer,
            config: PeerClient.Config(
                deviceID: identity.hostID, deviceLabel: "Dialer",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
    }

    private static func dialed(_ dialer: LoopbackPeerDialer, host: String) -> Bool {
        dialer.dialed.contains {
            if case .lan(let h, _) = $0 { return h == host }
            return false
        }
    }

    @Test func guestPinIsNeverDialedAMemberIs() async throws {
        let memberHost = try await HostEnd(bridge: FakeSyncBridge())
        let guestHost = try await HostEnd(bridge: FakeSyncBridge())
        let me = DeviceIdentity()
        await memberHost.admit(me)
        await guestHost.admit(me)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "member.local", to: memberHost.listener)
        dialer.route(host: "guest.local", to: guestHost.listener)
        let store = InMemoryPairedDeviceStore(seed: [
            memberHost.pin(lanHost: "member.local"),
            // A guest declaring `mac`, pinned with `canHost` and an address: the old rule dialed it.
            guestHost.pin(lanHost: "guest.local", trust: .guest),
        ])
        let client = makePeerClient(identity: me, store: store, dialer: dialer)
        _ = await client.start()

        let connected = await poll {
            (await client.presences()).filter { $0.connected }.map(\.deviceID)
        }
        #expect(connected == [memberHost.identity.hostID])
        await client.reconcile()
        try await Task.sleep(for: .milliseconds(200))
        #expect(Self.dialed(dialer, host: "member.local"))
        #expect(!Self.dialed(dialer, host: "guest.local"))
        #expect(!(await client.presences()).contains { $0.deviceID == guestHost.identity.hostID })
        #expect(!GuestMeshFixture.logLines(
            "mesh: not dialing guest \(GuestMeshFixture.short(guestHost.identity.hostID)) (kind=mac)"
        ).isEmpty)

        // A member pin that becomes a guest (T3-9) stops being dialed and loses its live session.
        await store.upsert(memberHost.pin(lanHost: "member.local", trust: .guest))
        await client.reconcile()
        let gone = await poll {
            (await client.presences()).contains { $0.deviceID == memberHost.identity.hostID }
                ? [] : [true]
        }
        #expect(gone.first == true)
        let hostSideGone = await poll {
            await memberHost.host.hasConnection(deviceID: me.hostID) ? [] : [true]
        }
        #expect(hostSideGone.first == true)

        await client.stop()
        await memberHost.host.stop()
        await guestHost.host.stop()
    }

    /// Answers one device's pin as a member to the first `device(_:)` read (the dial loop's check) and as a guest to
    /// every later one, as if a roster turned it into a guest while the dial was in flight.
    private actor FlippingPinStore: PairedDeviceStore {
        private let inner: InMemoryPairedDeviceStore
        private let flippedID: String
        private var reads = 0

        init(seed: PairedDevice) {
            inner = InMemoryPairedDeviceStore(seed: [seed])
            flippedID = seed.deviceID
        }

        func device(_ id: String) async -> PairedDevice? {
            guard var pin = await inner.device(id) else { return nil }
            guard id == flippedID else { return pin }
            reads += 1
            if reads > 1 {
                pin.trust = .guest
                pin.grant = nil
            }
            return pin
        }
        func all() async -> [PairedDevice] { await inner.all() }
        func upsert(_ device: PairedDevice) async { await inner.upsert(device) }
        func remove(_ id: String) async { await inner.remove(id) }
    }

    private actor Landed {
        private(set) var revocations: [[CredentialTombstone]] = []
        func add(_ tombstones: [CredentialTombstone]) { revocations.append(tombstones) }
    }

    private func dialAndCollectRevocations(flipping: Bool) async throws -> (Landed, HostEnd) {
        // The host's first pushes after the welcome include `credentialRevoked`
        // (`GuestOfferingBridge.credentialTombstones`).
        let host = try await HostEnd(bridge: GuestOfferingBridge())
        let me = DeviceIdentity()
        await host.admit(me)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "host.local", to: host.listener)
        let pin = host.pin(lanHost: "host.local")
        let store: any PairedDeviceStore
        if flipping {
            store = FlippingPinStore(seed: pin)
        } else {
            store = InMemoryPairedDeviceStore(seed: [pin])
        }
        let client = makePeerClient(identity: me, store: store, dialer: dialer)
        let landed = Landed()
        await client.setCredentialHandlers(
            manifest: { nil }, seal: { _ in nil }, landUpdate: { _ in },
            landRevocation: { tombstones, _ in await landed.add(tombstones) })
        _ = await client.start()
        // Wait until the host saw the dial and its pushes had time to arrive.
        _ = await poll { Self.dialed(dialer, host: "host.local") ? [true] : [] }
        if flipping {
            // An absence: give the host's pushes the window they would have needed to land.
            try await Task.sleep(for: .milliseconds(400))
        } else {
            // The control waits on the landing itself: under load a fixed window can end first.
            _ = await poll(timeout: .seconds(10)) { await landed.revocations }
        }
        await client.stop()
        return (landed, host)
    }

    /// Critic, table F: a dialed host pinned as a guest is closed at its welcome (G4), before a `credentialRevoked` it
    /// sends is landed. The control: the same host pinned as a member has its revocation landed.
    @Test func guestHostIsClosedAtWelcomeBeforeItsRevocationLands() async throws {
        let (memberLanded, memberHost) = try await dialAndCollectRevocations(flipping: false)
        #expect(await memberLanded.revocations == [[GuestOfferingBridge.tombstone]])
        await memberHost.host.stop()

        let (guestLanded, guestHost) = try await dialAndCollectRevocations(flipping: true)
        #expect(await guestLanded.revocations.isEmpty)
        #expect(!GuestMeshFixture.logLines(
            "mesh: not dialing guest \(GuestMeshFixture.short(guestHost.identity.hostID)) (kind=mac)"
        ).isEmpty)
        await guestHost.host.stop()
    }
}
