import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Owner decision z (tenancy plan §7.1.8, Q6): `nucleic-hostd` pairs its own WinUI renderer through
/// `AppStore.beginLocalRendererPairing`, and since T3 every first pairing asks the user. The node
/// opens no pairing window for that code, so before the fix `requestInboundPairing` declined the
/// renderer at once and a fresh install could never connect it to its own host. The store arms the
/// code as the local renderer's (`beginPairing(localRenderer: true)`), so a renderer-like client's
/// first pairing over the loopback is pinned as a member and nothing is asked. Driven through the
/// store's real entry point against a real node and `SyncHost`, as `AppStorePairingDecisionTests`
/// drives the sheet's answer path.
@MainActor
@Suite(
    "AppStore local renderer pairing", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreLocalRendererPairingTests {
    private nonisolated static func isOutcome(_ event: SyncClient.Event) -> Bool {
        switch event {
        case .ready, .wireError, .failed, .closed: true
        default: false
        }
    }

    /// A loopback peer in the plain `ip:port` form (what Network.framework's listeners report).
    /// `isLoopbackPeer` reads it as loopback.
    private nonisolated static let listenerFormattedPeer = "127.0.0.1:50321"

    /// SwiftNIO's own rendering of a loopback peer (`SocketAddress.description`), which is what the
    /// host daemon's listener on Windows reports for an accepted connection. `isLoopbackPeer` accepts
    /// exactly NIO's tagged loopback forms (`[IPv4]127.0.0.1:port`, `[IPv6]::1:port`), so this
    /// is the form the renderer arrives with in production.
    private nonisolated static let nioDescriptionPeer = "[IPv4]127.0.0.1:51900"

    /// NIO's tagged form of a peer that is not on the loopback: the tag does not make it local.
    private nonisolated static let nioDescriptionLANPeer = "[IPv4]192.168.1.5:51900"

    /// The server end of a `MemoryChannel` pair reporting `peerDescription`, as the hostd's
    /// loopback-only listener's channels do.
    private final class LoopbackPeerChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        let peerDescription: String
        let transport: SyncTransportHint? = .lan

        init(_ inner: MemoryChannel, peerDescription: String) {
            self.inner = inner
            self.peerDescription = peerDescription
        }

        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) { inner.send(frame) }
        func close() { inner.close() }
    }

    /// What `HostdRendezvous` carries to the WinUI renderer: the host's identity key and the code
    /// from the store. The client declares kind `windows` and asks for no grants, as the renderer
    /// does. Returns once the client has started, with the recorder its events land in.
    private func startRendererPairing(
        identity: DeviceIdentity, hostIdentity: DeviceIdentity, code: Data,
        listener: ManualListener, requestedGrants: [DeviceGrant]? = nil,
        peerDescription: String = AppStoreLocalRendererPairingTests.listenerFormattedPeer
    ) async -> (SyncClient, EventRecorder) {
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        listener.push(LoopbackPeerChannel(serverChannel, peerDescription: peerDescription))
        let client = SyncClient(
            channel: clientChannel, identity: identity,
            hostStaticKey: hostIdentity.staticPublicKey, mode: .pair(secret: code),
            deviceID: identity.hostID, deviceLabel: "WinUI renderer", scopeClaim: .control,
            deviceKind: "windows", clientCaps: WireClientCapabilities(mesh: 1, canSyncRoster: true),
            requestedGrants: requestedGrants)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        return (client, recorder)
    }

    /// `startRendererPairing`, then wait for the outcome.
    private func rendererPairing(
        identity: DeviceIdentity, hostIdentity: DeviceIdentity, code: Data,
        listener: ManualListener, requestedGrants: [DeviceGrant]? = nil,
        peerDescription: String = AppStoreLocalRendererPairingTests.listenerFormattedPeer
    ) async -> (SyncClient, SyncClient.Event) {
        let (client, recorder) = await startRendererPairing(
            identity: identity, hostIdentity: hostIdentity, code: code, listener: listener,
            requestedGrants: requestedGrants, peerDescription: peerDescription)
        return (client, await recorder.waitFor { Self.isOutcome($0) })
    }

    @Test func aRendererPairsAsAMemberWithoutASheet() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let store = fixture.store
        // The node's inbound policy is not auto-approve and no pairing window is open: what a hostd on a
        // fresh install looks like. Only `beginLocalRendererPairing` arms anything.
        let code = try #require(await store.beginLocalRendererPairing(port: 50321))

        let renderer = DeviceIdentity()
        let (client, outcome) = await rendererPairing(
            identity: renderer, hostIdentity: runtime.identity, code: code, listener: listener)
        guard case .ready(let welcome) = outcome else {
            Issue.record("the local renderer was not welcomed: \(outcome)")
            await store.stopSyncServer()
            return
        }
        #expect(welcome.grant == nil)
        let pin = try #require(await runtime.pairedStore.device(renderer.hostID))
        #expect(!pin.isGuest)
        #expect(pin.trust == nil)
        #expect(pin.grant == nil)
        #expect(pin.scope == .control)
        #expect(pin.kind.rawValue == "windows")
        // No sheet, now or later: nothing pending on the store and the approval state untouched.
        #expect(store.pendingMacPairRequest == nil)
        #expect(store.macPairApprovalState == .closed)
        // The pin reaches the store's own roster through the node's fold.
        _ = await store.hydrangeaNode?.pairedDevices()
        #expect(await hydrangeaEventually {
            await MainActor.run {
                store.pairedDevices.contains { $0.deviceID == renderer.hostID && !$0.isGuest }
            }
        })

        await client.disconnect()
        await store.stopSyncServer()
    }

    /// The code is one use, and a renderer that asks for grants is refused outright: nothing is
    /// pinned for either, and no sheet opens.
    @Test func theCodeIsSingleUseAndCarriesNoGrants() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let store = fixture.store
        let code = try #require(await store.beginLocalRendererPairing(port: 50321))

        let greedy = DeviceIdentity()
        let (greedyClient, refused) = await rendererPairing(
            identity: greedy, hostIdentity: runtime.identity, code: code, listener: listener,
            requestedGrants: [.meshView, .meshDispatch])
        guard case .wireError(let wire) = refused else {
            Issue.record("a renderer that requested grants was not refused: \(refused)")
            await store.stopSyncServer()
            return
        }
        #expect(wire.code == .unauthorized)
        #expect(await runtime.pairedStore.device(greedy.hostID) == nil)
        await greedyClient.disconnect()

        let first = DeviceIdentity()
        let (firstClient, firstOutcome) = await rendererPairing(
            identity: first, hostIdentity: runtime.identity, code: code, listener: listener)
        guard case .ready = firstOutcome else {
            Issue.record("the local renderer was not welcomed: \(firstOutcome)")
            await store.stopSyncServer()
            return
        }

        let second = DeviceIdentity()
        let (secondClient, secondOutcome) = await rendererPairing(
            identity: second, hostIdentity: runtime.identity, code: code, listener: listener)
        if case .ready = secondOutcome { Issue.record("a spent renderer code admitted a second device") }
        #expect(await runtime.pairedStore.device(second.hostID) == nil)
        #expect(store.pendingMacPairRequest == nil)
        #expect(store.macPairApprovalState == .closed)

        await firstClient.disconnect()
        await secondClient.disconnect()
        await store.stopSyncServer()
    }

    /// What the renderer meets in production: the host daemon's listener on Windows reports its peers
    /// in SwiftNIO's tagged form (`[IPv4]127.0.0.1:51900`), and the loopback check accepts exactly
    /// NIO's tagged loopback forms. The renderer is pinned as a member and nothing is asked, as with
    /// the plain `ip:port` form in the first test.
    @Test func aRendererReportingNIOsTaggedLoopbackFormIsPinnedWithoutASheet() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let store = fixture.store
        let code = try #require(await store.beginLocalRendererPairing(port: 50321))

        let renderer = DeviceIdentity()
        let (client, outcome) = await rendererPairing(
            identity: renderer, hostIdentity: runtime.identity, code: code, listener: listener,
            peerDescription: Self.nioDescriptionPeer)
        guard case .ready(let welcome) = outcome else {
            Issue.record("a renderer on NIO's tagged loopback form was not welcomed: \(outcome)")
            await store.stopSyncServer()
            return
        }
        #expect(welcome.grant == nil)
        let pin = try #require(await runtime.pairedStore.device(renderer.hostID))
        #expect(!pin.isGuest)
        #expect(pin.trust == nil)
        #expect(pin.grant == nil)
        #expect(pin.scope == .control)
        #expect(store.pendingMacPairRequest == nil)
        #expect(store.macPairApprovalState == .closed)

        await client.disconnect()
        await store.stopSyncServer()
    }

    /// NIO's tag is not what makes a peer local: a renderer whose channel reports a LAN address in
    /// NIO's form (`[IPv4]192.168.1.5:51900`) is not pinned on the strength of the code. It takes
    /// the ordinary pairing path, as any other device would, and that path asks the user only
    /// while a pairing window is open. The renderer code opens none, so the node declines it at once
    /// (`requestInboundPairing`): the joiner is refused, nothing is pinned, and no sheet opens.
    @Test func aRendererReportingANonLoopbackAddressInNIOsFormIsNotPinned() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let store = fixture.store
        let code = try #require(await store.beginLocalRendererPairing(port: 50321))

        let renderer = DeviceIdentity()
        let (client, recorder) = await startRendererPairing(
            identity: renderer, hostIdentity: runtime.identity, code: code, listener: listener,
            peerDescription: Self.nioDescriptionLANPeer)

        // Not recognised as the local renderer: the ordinary path, which with no pairing window open
        // declines. The joiner is refused, not welcomed, and nothing is pinned or asked.
        let outcome = await recorder.waitFor { Self.isOutcome($0) }
        guard case .wireError(let wire) = outcome else {
            Issue.record("a renderer on a non-loopback address was not refused: \(outcome)")
            await client.disconnect()
            await store.stopSyncServer()
            return
        }
        #expect(wire.code == .unauthorized)
        #expect(await runtime.pairedStore.device(renderer.hostID) == nil)
        #expect(store.pendingMacPairRequest == nil)
        #expect(store.macPairApprovalState == .closed)

        // The code was not spent on it: the real renderer, on the loopback, still pairs with it.
        let local = DeviceIdentity()
        let (localClient, localOutcome) = await rendererPairing(
            identity: local, hostIdentity: runtime.identity, code: code, listener: listener,
            peerDescription: Self.nioDescriptionPeer)
        if case .ready = localOutcome {} else {
            Issue.record("the loopback renderer was not welcomed after the refusal: \(localOutcome)")
        }
        #expect(await runtime.pairedStore.device(local.hostID) != nil)
        await localClient.disconnect()

        await client.disconnect()
        await store.stopSyncServer()
    }
}
