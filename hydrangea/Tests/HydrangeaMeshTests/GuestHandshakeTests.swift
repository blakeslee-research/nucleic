import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Tenancy plan §3.4, §3.5 and §4 at the accepting host (`ConnectionHandler`): a `headless`
/// device pairs through the same approval as a Mac, may be pinned as a guest under a signed
/// grant, cannot promote its kind on reconnect, and is refused while it holds no grant.
@Suite struct GuestHandshakeTests {
    private func isOutcome(_ event: SyncClient.Event) -> Bool {
        if case .wireError = event { return true }
        if case .ready = event { return true }
        return false
    }

    /// Pair `client` against a fresh pairing window on `host`.
    private func pairHeadless(
        host: SyncHost, listener: ManualListener, identity: DeviceIdentity,
        requestedGrants: [DeviceGrant]? = nil
    ) async -> SyncClient.Event {
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        listener.push(serverChannel)
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientChannel, identity: identity, hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: identity.hostID,
            deviceLabel: "Tool", scopeClaim: .control,
            deviceKind: PeerKind.headless.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1, canSyncRoster: true, canHoldGuests: true),
            requestedGrants: requestedGrants)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        return await recorder.waitFor { self.isOutcome($0) }
    }

    /// Reconnect `identity` to `host` over IK, declaring `kind`.
    private func reconnect(
        host: SyncHost, listener: ManualListener, hostIdentity: DeviceIdentity,
        identity: DeviceIdentity, kind: PeerKind
    ) async -> SyncClient.Event {
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        listener.push(serverChannel)
        let client = SyncClient(
            channel: clientChannel, identity: identity,
            hostStaticKey: hostIdentity.staticPublicKey, mode: .reconnect,
            deviceID: identity.hostID, deviceLabel: "Tool", deviceKind: kind.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        return await recorder.waitFor { self.isOutcome($0) }
    }

    /// A new `headless` device is no longer trust-on-first-use: the bridge decides. Declined
    /// pins nothing; a guest decision pins trust and grant at the grant's floor and returns the
    /// grant in `Welcome`.
    @Test func inboundHeadlessPairingRequiresApproval() async throws {
        let bridge = FakeSyncBridge()
        await bridge.setApproveMacPairing(false)
        let hostIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)

        let declinedDevice = DeviceIdentity()
        let declined = await pairHeadless(
            host: host, listener: listener, identity: declinedDevice,
            requestedGrants: [.meshView, .meshDispatch])
        guard case .wireError(let wire) = declined else {
            Issue.record("expected a decline"); await host.stop(); return
        }
        #expect(wire.code == .unauthorized)
        #expect(await store.all().isEmpty)
        let ask = try #require(await bridge.inboundPairingAsks.first)
        #expect(ask.deviceID == declinedDevice.hostID)
        #expect(ask.kind == .headless)
        #expect(ask.requestedGrants == [.meshView, .meshDispatch])
        #expect(ask.staticPublicKey == declinedDevice.staticPublicKey)

        let guestDevice = DeviceIdentity()
        let issued = try GuestGrant.issue(
            to: guestDevice.hostID,
            terms: GuestGrantTerms(grants: [.meshView, .meshDispatch], projects: ["all"]),
            revision: 1, grantedAtMilliseconds: 1_000, by: hostIdentity)
        await bridge.setInboundPairingDecider { _ in .guest(issued) }
        let accepted = await pairHeadless(
            host: host, listener: listener, identity: guestDevice,
            requestedGrants: [.meshView, .meshDispatch])
        guard case .ready(let welcome) = accepted else {
            Issue.record("expected a welcome"); await host.stop(); return
        }
        #expect(welcome.grant == issued)
        #expect(welcome.grantedScope == .control)
        let pinned = try #require(await store.device(guestDevice.hostID))
        #expect(pinned.trust == .guest)
        #expect(pinned.grant == issued)
        #expect(pinned.scope == .control)
        #expect(pinned.kind == .headless)
        #expect(pinned.wireObservation?.lastAdvertisedCanHoldGuests == true)
        await host.stop()
    }

    /// A guest that reconnects declaring `mac` keeps its pinned kind, is not offered a Mac
    /// promotion, and is welcomed with its grant.
    @Test func guestReconnectCannotPromoteKind() async throws {
        let bridge = FakeSyncBridge()
        let hostIdentity = DeviceIdentity()
        let guest = DeviceIdentity()
        let issued = try GuestGrant.issue(
            to: guest.hostID, terms: GuestGrantTerms(grants: [.meshView], projects: ["all"]),
            revision: 1, grantedAtMilliseconds: 1_000, by: hostIdentity)
        let store = InMemoryPairedDeviceStore(seed: [PairedDevice(
            deviceID: guest.hostID, label: "Tool", staticPublicKey: guest.staticPublicKey,
            scope: .view, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .headless,
            trust: .guest, grant: issued)])
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)

        let outcome = await reconnect(
            host: host, listener: listener, hostIdentity: hostIdentity, identity: guest,
            kind: .mac)
        guard case .ready(let welcome) = outcome else {
            Issue.record("expected a welcome"); await host.stop(); return
        }
        #expect(welcome.grant == issued)
        #expect(welcome.grantedScope == .view)
        #expect(await bridge.macPairingRequests.isEmpty)
        let pinned = try #require(await store.device(guest.hostID))
        #expect(pinned.kind == .headless)
        #expect(pinned.capabilities == .none)
        #expect(pinned.trust == .guest)
        #expect(pinned.scope == .view)
        await host.stop()
    }

    /// A guest pinned without a grant (introduced by a member that predates guests) is refused
    /// until a Mac confirms it.
    @Test func grantlessGuestHelloRefused() async throws {
        let bridge = FakeSyncBridge()
        let hostIdentity = DeviceIdentity()
        let guest = DeviceIdentity()
        let store = InMemoryPairedDeviceStore(seed: [PairedDevice(
            deviceID: guest.hostID, label: "Box", staticPublicKey: guest.staticPublicKey,
            scope: .view, pairedAt: Date(timeIntervalSince1970: 1_000), kind: .headless,
            trust: .guest, grant: nil)])
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        let listener = ManualListener()
        try await host.start(listener: listener)

        let outcome = await reconnect(
            host: host, listener: listener, hostIdentity: hostIdentity, identity: guest,
            kind: .headless)
        guard case .wireError(let wire) = outcome else {
            Issue.record("expected a refusal"); await host.stop(); return
        }
        #expect(wire.code == .unauthorized)
        #expect(wire.message == MeshPairing.guestAwaitingConfirmationMessage)
        #expect(await store.device(guest.hostID)?.grant == nil)
        await host.stop()
    }
}
