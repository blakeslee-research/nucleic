import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import HydrangeaMesh

@Suite struct HydrangeaRendezvousRuntimeTests {
    private static let now: UInt64 = 1_700_000_000_000

    @Test func fetcherCachesPositiveAndRejectsSameGenerationReplayAfterCacheClear() async throws {
        let identity = DeviceIdentity()
        let endpoint = HydrangeaRendezvousEndpoint(
            kind: "tailnet", host: "100.64.0.2", port: 43_763)
        let envelope = try HydrangeaRendezvousEnvelope(
            signing: HydrangeaRendezvousRecord(
                hostID: identity.hostID,
                signingPublicKey: identity.signingPublicKey,
                generationID: 9,
                sequence: 4,
                issuedAtMilliseconds: Self.now,
                expiresAtMilliseconds: Self.now + 120_000,
                endpoints: [endpoint]),
            with: identity)
        let probe = RendezvousFetchProbe(envelope: envelope)
        let client = HydrangeaRendezvousClient(
            nowMilliseconds: { Self.now },
            fetch: { hostID, token, relayURL in
                await probe.fetch(hostID: hostID, token: token, relayURL: relayURL)
            })

        let first = await client.endpoints(
            hostID: identity.hostID,
            membershipToken: "membership",
            relayURL: "https://relay.example",
            pinnedSigningPublicKey: identity.signingPublicKey)
        let cached = await client.endpoints(
            hostID: identity.hostID,
            membershipToken: "membership",
            relayURL: "https://relay.example",
            pinnedSigningPublicKey: identity.signingPublicKey)
        #expect(first == [.tailnet(host: "100.64.0.2", port: 43_763)])
        #expect(cached == first)
        #expect(await probe.callCount() == 1)

        await client.clearCache()
        #expect(await client.endpoints(
            hostID: identity.hostID,
            membershipToken: "membership",
            relayURL: "https://relay.example",
            pinnedSigningPublicKey: identity.signingPublicKey).isEmpty)
        #expect(await probe.callCount() == 2)
    }

    @Test func unpairDropsThePinBeforeAStalledRelayRevocationCompletes() async {
        let local = DeviceIdentity()
        let remote = DeviceIdentity()
        let store = InMemoryPairedDeviceStore(seed: [PairedDevice(
            deviceID: remote.hostID,
            label: "Remote",
            staticPublicKey: remote.staticPublicKey,
            signingPublicKey: remote.signingPublicKey,
            pairedAt: Date(),
            kind: .mac,
            capabilities: .hostAndAgents,
            relayMembershipToken: "membership")])
        let revocations = RendezvousRevocationProbe()
        let client = PeerClient(
            identity: local,
            store: store,
            dialer: FailingRendezvousDialer(),
            config: .init(
                deviceID: local.hostID,
                deviceLabel: "Local",
                revokeRelayMembership: { await revocations.revoke($0) }))

        let operation = Task { await client.unpair(remote.hostID) }
        await revocations.waitUntilSuspended()

        #expect(await revocations.deviceIDs() == [remote.hostID])
        #expect(await store.device(remote.hostID) == nil)
        await revocations.finish()
        await operation.value
    }

    @Test func pairingRejectsWelcomeThatDisagreesWithPayloadSigningPin() async throws {
        let hostIdentity = DeviceIdentity()
        let listener = ManualListener()
        let host = SyncHost(
            identity: hostIdentity,
            bridge: FakeSyncBridge(),
            store: InMemoryPairedDeviceStore(),
            directPathEnabled: false)
        try await host.start(listener: listener)
        let original = await host.beginPairing(lanHost: "pair-host", lanPort: 43_763)
        let tampered = PairingPayload(
            protocolVersion: original.protocolVersion,
            hostName: original.hostName,
            hostStaticKey: original.hostStaticKey,
            pairingSecret: original.pairingSecret,
            hostSigningPublicKey: DeviceIdentity().signingPublicKey,
            lanHost: original.lanHost,
            lanPort: original.lanPort)
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "pair-host", to: listener)
        let clientIdentity = DeviceIdentity()
        let clientStore = InMemoryPairedDeviceStore()
        let client = PeerClient(
            identity: clientIdentity,
            store: clientStore,
            dialer: dialer,
            config: .init(
                deviceID: clientIdentity.hostID,
                deviceLabel: "Joining Mac",
                directEnabled: false))

        await #expect(throws: PeerPairError.signingKeyMismatch) {
            try await client.pair(with: tampered.qrString())
        }
        #expect(await clientStore.all().isEmpty)
        await host.stop()
    }

    @Test func rosterMayFillButNeverReplaceASigningPin() async {
        let peer = DeviceIdentity()
        let introduced = DeviceIdentity()
        let replacement = DeviceIdentity().signingPublicKey
        let pairedAt = Date(timeIntervalSince1970: 100)
        let member = MeshMember(
            deviceID: peer.hostID,
            label: "Peer",
            kind: .mac,
            capabilities: .hostAndAgents,
            staticPublicKey: peer.staticPublicKey,
            signingPublicKey: introduced.signingPublicKey,
            pairedAt: pairedAt)

        let legacyStore = InMemoryPairedDeviceStore(seed: [PairedDevice(
            deviceID: peer.hostID,
            label: "Peer",
            staticPublicKey: peer.staticPublicKey,
            pairedAt: pairedAt,
            kind: .mac,
            capabilities: .hostAndAgents)])
        #expect(await MeshRosterMerge.apply(
            .init(members: [member], tombstones: []),
            into: legacyStore,
            selfDeviceID: "self"))
        #expect(await legacyStore.device(peer.hostID)?.signingPublicKey
            == introduced.signingPublicKey)

        let pinnedStore = InMemoryPairedDeviceStore(seed: [PairedDevice(
            deviceID: peer.hostID,
            label: "Peer",
            staticPublicKey: peer.staticPublicKey,
            signingPublicKey: replacement,
            pairedAt: pairedAt,
            kind: .mac,
            capabilities: .hostAndAgents)])
        _ = await MeshRosterMerge.apply(
            .init(members: [member], tombstones: []),
            into: pinnedStore,
            selfDeviceID: "self")
        #expect(await pinnedStore.device(peer.hostID)?.signingPublicKey == replacement)
    }

}

private actor RendezvousFetchProbe {
    private let envelope: HydrangeaRendezvousEnvelope?
    private var calls = 0

    init(envelope: HydrangeaRendezvousEnvelope?) { self.envelope = envelope }

    func fetch(hostID: String, token: String, relayURL: String?) -> HydrangeaRendezvousEnvelope? {
        _ = (hostID, token, relayURL)
        calls += 1
        return envelope
    }

    func callCount() -> Int { calls }
}

private actor RendezvousRevocationProbe {
    private var values: [String] = []
    private var continuation: CheckedContinuation<Void, Never>?

    func revoke(_ deviceID: String) async {
        values.append(deviceID)
        await withCheckedContinuation { continuation = $0 }
    }

    func waitUntilSuspended() async {
        while continuation == nil { await Task.yield() }
    }

    func finish() {
        continuation?.resume()
        continuation = nil
    }

    func deviceIDs() -> [String] { values }
}

private struct FailingRendezvousDialer: PeerDialer {
    func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
        _ = endpoint
        throw PeerDialError.unreachable("unused")
    }
}

private final class RendezvousURLProtocol: URLProtocol {
    struct Response {
        let status: Int
        let body: Data
        init(status: Int, body: Data = Data()) {
            self.status = status
            self.body = body
        }
    }

    static let probe = RendezvousHTTPProbe()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let reply = Self.probe.consume(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: reply.status,
            httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class RendezvousHTTPProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [RendezvousURLProtocol.Response] = []
    private var requests: [URLRequest] = []

    func reset(responses: [RendezvousURLProtocol.Response]) {
        lock.withLock {
            self.responses = responses
            requests = []
        }
    }
    func consume(_ request: URLRequest) -> RendezvousURLProtocol.Response {
        lock.withLock {
            requests.append(Self.materializingBody(in: request))
            return responses.isEmpty ? .init(status: 500) : responses.removeFirst()
        }
    }

    /// Darwin URLSession commonly promotes `httpBody` to a stream before URLProtocol sees it.
    /// Snapshot that stream so the same exact-contract assertions run on both URL loading stacks.
    private static func materializingBody(in original: URLRequest) -> URLRequest {
        var request = original
        guard request.httpBody == nil, let stream = request.httpBodyStream else { return request }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = buffer.withUnsafeMutableBufferPointer { storage in
                stream.read(storage.baseAddress!, maxLength: storage.count)
            }
            guard count > 0 else { break }
            body.append(contentsOf: buffer.prefix(count))
        }
        request.httpBodyStream = nil
        request.httpBody = body
        return request
    }
}
