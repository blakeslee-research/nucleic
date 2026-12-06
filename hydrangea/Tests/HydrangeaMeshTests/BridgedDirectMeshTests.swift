import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaCore
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Bridged direct end to end (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3, B2): three real nodes over
/// in-memory pipes. Client C reaches Mac B only over the relay and Mac A over the LAN; A reaches
/// B over the LAN. C's relay session to B moves onto a leg carried through A, carries traffic,
/// and falls back to the relay without losing anything when A's onward link goes away.
@Suite(.serialized) struct BridgedDirectMeshTests {
    /// Routes a dial by host (or relay token) to a node's listener, tagging both channel ends
    /// with the candidate's transport so relay sessions get their multipath wrappers.
    private final class Router: PeerDialer, @unchecked Sendable {
        private let lock = NSLock()
        private var routes: [String: ManualListener] = [:]

        func route(_ host: String, to listener: ManualListener) {
            lock.withLock { routes[host] = listener }
        }

        func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
            let host = switch endpoint {
            case .lan(let host, _), .tailnet(let host, _): host
            case .bonjour(let serviceName, _): serviceName
            case .relay(_, let membershipToken): membershipToken
            }
            guard let listener = lock.withLock({ routes[host] }) else {
                throw PeerDialError.unreachable("no route to \(host)")
            }
            let channels = MemoryChannel.pair(transport: endpoint.transport)
            listener.push(channels.server)
            return channels.client
        }
    }

    private struct Node {
        let identity: DeviceIdentity
        let bridge: FakeSyncBridge
        let store = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host: SyncHost

        init(_ identity: DeviceIdentity, name: String, peers: [PeerSummary] = []) async throws {
            self.identity = identity
            bridge = FakeSyncBridge(
                hostInfo: HostInfo(hostID: identity.hostID, hostName: name),
                capabilities: WireCapabilities(
                    canModifyToolInput: true, allowAlwaysScopes: [.session],
                    canListPeers: true, canDirectConnect: true, canBridge: true),
                peers: peers)
            host = SyncHost(
                identity: identity, bridge: bridge, store: store,
                dedupGrace: .milliseconds(50), directPathEnabled: true)
            await host.setBridgingEnabledForTesting(true)
            try await host.start(listener: listener)
        }

        func pin(_ other: DeviceIdentity, _ label: String) async {
            await store.upsert(PairedDevice(
                deviceID: other.hostID, label: label, staticPublicKey: other.staticPublicKey,
                scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents))
        }
    }

    private func client(
        _ identity: DeviceIdentity, label: String, dialer: Router,
        store: InMemoryPairedDeviceStore, punchEnabled: Bool = true
    ) -> PeerClient {
        var config = PeerClient.Config(
            deviceID: identity.hostID, deviceLabel: label,
            maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
            directEnabled: true)
        config.bridgeEnabled = true
        config.punchEnabled = punchEnabled
        // Quick retries: under a loaded parallel run a first attempt can fail on a timeout, and
        // the production 60 s backoff would outlast the test.
        // The 30 s direct poll stays: it paces the round-trip monitor, which must not flap here.
        config.directRetrySchedule = DirectRetrySchedule(
            quickAttempts: 1000, quickDelay: .milliseconds(300), settleAfterPoke: .milliseconds(50))
        return PeerClient(identity: identity, store: store, dialer: dialer, config: config)
    }

    @Test func relaySessionBridgesThroughASiblingAndFailsBackWhenTheBridgeGoes() async throws {
        let aID = DeviceIdentity(), bID = DeviceIdentity(), cID = DeviceIdentity()
        let b = try await Node(bID, name: "Mac B")
        // A's own peer list says it reaches B over the LAN (what the node reports in production).
        let a = try await Node(aID, name: "Mac A", peers: [
            PeerSummary(deviceID: bID.hostID, label: "Mac B", kind: .mac, online: true,
                        bridgeTransport: .lan),
        ])
        await b.pin(aID, "Mac A")
        await b.pin(cID, "Mac C")
        await a.pin(cID, "Mac C")

        let router = Router()
        router.route("mac-a.lan", to: a.listener)
        router.route("mac-b.lan", to: b.listener)
        router.route("relay-b", to: b.listener)

        // A's outbound client: a LAN session to B, and the uplink A's host bridges through.
        let aClientStore = InMemoryPairedDeviceStore()
        await aClientStore.upsert(PairedDevice(
            deviceID: bID.hostID, label: "Mac B", staticPublicKey: bID.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "mac-b.lan:1")))
        let aClient = client(aID, label: "Mac A", dialer: router, store: aClientStore)
        await a.host.setBridgeUplink(aClient)
        _ = await aClient.start()
        let aToB = await poll(timeout: .seconds(10)) {
            (await aClient.presences()).filter { $0.deviceID == bID.hostID && $0.connected }
        }
        try #require(aToB.first?.transport == .lan)

        // C: A over the LAN, B over the relay only. The punch is off (on loopback it always
        // wins), so the session-long driver goes straight to its bridge fallback.
        let cStore = InMemoryPairedDeviceStore()
        await cStore.upsert(PairedDevice(
            deviceID: aID.hostID, label: "Mac A", staticPublicKey: aID.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "mac-a.lan:1")))
        await cStore.upsert(PairedDevice(
            deviceID: bID.hostID, label: "Mac B", staticPublicKey: bID.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            relayMembershipToken: "relay-b"))
        let cClient = client(cID, label: "Mac C", dialer: router, store: cStore, punchEnabled: false)
        _ = await cClient.start()

        let bridged = await poll(timeout: .seconds(40)) {
            (await cClient.presences()).filter {
                $0.deviceID == bID.hostID && $0.connected && $0.transport == .direct
            }
        }
        try #require(!bridged.isEmpty, "C's relay session to B should move onto the bridged leg")
        let outcome = bridged.first?.directOutcome
        #expect(outcome?.result == .bridged)
        #expect(outcome?.bridgeDeviceID == aID.hostID)

        // Traffic rides the bridged leg: a session-list pull reaches B and is answered.
        let before = await b.bridge.sessionSummariesCalls
        await cClient.refreshAfterWake(reconnectStaleTransports: false)
        let answered = await poll(timeout: .seconds(10)) {
            await b.bridge.sessionSummariesCalls > before ? [true] : []
        }
        #expect(!answered.isEmpty)

        // A's onward link to B goes away: the bridge closes the stream, C's mux fails back to
        // the relay without a new handshake, and the session keeps working.
        await aClient.stop()
        let fellBack = await poll(timeout: .seconds(15)) {
            (await cClient.presences()).filter {
                $0.deviceID == bID.hostID && $0.connected && $0.transport == .relay
            }
        }
        #expect(!fellBack.isEmpty, "C should be back on the relay")
        let beforeRelay = await b.bridge.sessionSummariesCalls
        await cClient.refreshAfterWake(reconnectStaleTransports: false)
        let answeredOnRelay = await poll(timeout: .seconds(10)) {
            await b.bridge.sessionSummariesCalls > beforeRelay ? [true] : []
        }
        #expect(!answeredOnRelay.isEmpty)

        await cClient.stop()
        await a.host.stop()
        await b.host.stop()
    }

    /// A host with bridging off refuses an offer, and a bridge without a usable onward link
    /// answers `unreachable`: the attempt reports why and the session stays on the relay.
    @Test func aBridgeWithoutAnOnwardLinkReportsUnreachable() async throws {
        let aID = DeviceIdentity(), bID = DeviceIdentity(), cID = DeviceIdentity()
        let b = try await Node(bID, name: "Mac B")
        let a = try await Node(aID, name: "Mac A")  // no uplink installed
        await b.pin(cID, "Mac C")
        await a.pin(cID, "Mac C")
        let router = Router()
        router.route("mac-a.lan", to: a.listener)
        router.route("relay-b", to: b.listener)
        let cStore = InMemoryPairedDeviceStore()
        await cStore.upsert(PairedDevice(
            deviceID: aID.hostID, label: "Mac A", staticPublicKey: aID.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "mac-a.lan:1")))
        await cStore.upsert(PairedDevice(
            deviceID: bID.hostID, label: "Mac B", staticPublicKey: bID.staticPublicKey,
            scope: .control, pairedAt: Date(), kind: .mac, capabilities: .hostAndAgents,
            relayMembershipToken: "relay-b"))
        let cClient = client(cID, label: "Mac C", dialer: router, store: cStore, punchEnabled: false)
        _ = await cClient.start()

        let failed = await poll(timeout: .seconds(40)) {
            (await cClient.presences()).filter {
                $0.deviceID == bID.hostID && $0.directOutcome?.bridgeDeviceID == aID.hostID
            }
        }
        try #require(!failed.isEmpty)
        #expect(failed.first?.directOutcome?.result == .failed(.noGo))
        #expect(failed.first?.transport == .relay)

        await cClient.stop()
        await a.host.stop()
        await b.host.stop()
    }
}
