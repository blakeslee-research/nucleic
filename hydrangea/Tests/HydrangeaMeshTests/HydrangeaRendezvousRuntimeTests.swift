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

    @Test func publisherUsesOneGenerationMonotonicSequencesAndRetriesOneConflict() async throws {
        let identity = DeviceIdentity()
        let probe = RendezvousPublishProbe(outcomes: [.staleSequence, .published, .published])
        let publisher = HydrangeaRendezvousPublisher(
            identity: identity,
            generationID: 77,
            nowMilliseconds: { Self.now },
            jitter: { .zero },
            endpointProvider: { [.init(kind: "lan", host: "10.0.0.2", port: 43_763)] },
            publish: { await probe.publish($0) },
            delete: { await probe.delete() })

        await publisher.publishNow()
        await publisher.publishNow()

        let envelopes = await probe.publishedEnvelopes()
        #expect(envelopes.map(\.generationID) == [77, 77, 77])
        #expect(envelopes.map(\.sequence) == [1, 2, 3])
        #expect(await publisher.state() == .init(generationID: 77, sequence: 3, isRunning: false))
        let record = try envelopes[1].verifiedRecord(
            pinnedSigningPublicKey: identity.signingPublicKey,
            expectedHostID: identity.hostID,
            nowMilliseconds: Self.now)
        #expect(record.expiresAtMilliseconds - record.issuedAtMilliseconds == 120_000)
        #expect(await probe.deleteCount() == 0)
    }

    @Test func publisherDeletesInsteadOfPublishingWhenNoDirectCandidateExists() async {
        let probe = RendezvousPublishProbe(outcomes: [.published])
        let publisher = HydrangeaRendezvousPublisher(
            identity: DeviceIdentity(),
            generationID: 88,
            endpointProvider: { [] },
            publish: { await probe.publish($0) },
            delete: { await probe.delete() })

        await publisher.publishNow()

        #expect(await probe.publishedEnvelopes().isEmpty)
        #expect(await probe.deleteCount() == 1)
        #expect(await publisher.state().sequence == 0)
    }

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

    @Test func negativeAnswersCacheBrieflyAndRemainSoft() async {
        let identity = DeviceIdentity()
        let clock = RendezvousTestClock(Self.now)
        let probe = RendezvousFetchProbe(envelope: nil)
        let client = HydrangeaRendezvousClient(
            negativeTTLMilliseconds: 15_000,
            nowMilliseconds: { clock.now() },
            fetch: { hostID, token, relayURL in
                await probe.fetch(hostID: hostID, token: token, relayURL: relayURL)
            })

        for _ in 0..<2 {
            #expect(await client.endpoints(
                hostID: identity.hostID,
                membershipToken: "membership",
                relayURL: nil,
                pinnedSigningPublicKey: identity.signingPublicKey).isEmpty)
        }
        #expect(await probe.callCount() == 1)
        clock.advance(by: 15_001)
        #expect(await client.endpoints(
            hostID: identity.hostID,
            membershipToken: "membership",
            relayURL: nil,
            pinnedSigningPublicKey: identity.signingPublicKey).isEmpty)
        #expect(await probe.callCount() == 2)
    }

    @Test func rendezvousFailurePreservesLiveLANPersistedLANTailnetRelayOrder() async {
        let identity = DeviceIdentity()
        let rendezvousClient = HydrangeaRendezvousClient(fetch: { _, _, _ in
            throw RendezvousTestError.fetchFailed
        })
        let rendezvous = HydrangeaRendezvousDiscovery(client: rendezvousClient)
        let fingerprint = DeviceIdentity.fingerprint(ofStaticKey: identity.staticPublicKey)
        await rendezvous.setContext(.init(
            hostID: identity.hostID,
            membershipToken: "membership",
            relayURL: nil,
            signingPublicKey: identity.signingPublicKey), forFingerprint: fingerprint)
        let liveLAN = PeerEndpoint.lan(host: "live.example", port: 43_763)
        let persistedLAN = PeerEndpoint.lan(host: "persisted.example", port: 43_763)
        let tailnet = PeerEndpoint.tailnet(host: "100.64.0.2", port: 43_763)
        let relay = PeerEndpoint.relay(baseURLString: nil, membershipToken: "membership")
        let discovery = PeerDiscoveryAggregator(sources: [
            FixedRendezvousDiscovery([liveLAN]), rendezvous,
        ])

        let live = await discovery.endpoints(forFingerprint: fingerprint)
        let candidates = PeerConnectionCandidatePlanner().candidates(
            explicitOrPersisted: [relay, tailnet, persistedLAN],
            liveDiscovered: live,
            purpose: .reconnect)

        #expect(candidates == [liveLAN, persistedLAN, tailnet, relay])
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

    @Test func legacyPairedDeviceDecodesWithoutSigningPin() throws {
        let data = try JSONEncoder().encode(LegacyRendezvousPairedDevice(
            deviceID: "legacy",
            label: "Legacy",
            staticPublicKey: Data(repeating: 1, count: 32),
            scope: .approve,
            pairedAt: Date(timeIntervalSince1970: 1)))
        let decoded = try JSONDecoder().decode(PairedDevice.self, from: data)
        #expect(decoded.signingPublicKey == nil)
    }

    @Test func pairingFallsBackFromFailedRendezvousAndPinsPayloadSigningKey() async throws {
        let hostIdentity = DeviceIdentity()
        let hostStore = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host = SyncHost(
            identity: hostIdentity,
            bridge: FakeSyncBridge(),
            store: hostStore,
            directPathEnabled: false)
        try await host.start(listener: listener)
        let payload = await host.beginPairing(
            lanHost: "pair-host", lanPort: 43_763,
            relay: .init(roomID: hostIdentity.hostID, token: "pair-membership"))
        let dialer = LoopbackPeerDialer()
        dialer.route(host: "pair-host", to: listener)
        let rendezvous = HydrangeaRendezvousDiscovery(client: HydrangeaRendezvousClient(
            fetch: { _, _, _ in throw RendezvousTestError.fetchFailed }))
        let discovery = PeerDiscoveryAggregator(sources: [rendezvous])
        let clientIdentity = DeviceIdentity()
        let clientStore = InMemoryPairedDeviceStore()
        let client = PeerClient(
            identity: clientIdentity,
            store: clientStore,
            dialer: dialer,
            config: .init(
                deviceID: clientIdentity.hostID,
                deviceLabel: "Joining Mac",
                directEnabled: false),
            discovery: discovery,
            rendezvousDiscovery: rendezvous)

        let presence = try await client.pair(with: payload.qrString())

        #expect(presence.deviceID == hostIdentity.hostID)
        #expect(await clientStore.device(hostIdentity.hostID)?.signingPublicKey
            == hostIdentity.signingPublicKey)
        await host.stop()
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

    @Test func relayAccessUsesExactRendezvousRevocationAndPairPurposeContract() async throws {
        let identity = DeviceIdentity()
        let envelope = try HydrangeaRendezvousEnvelope(
            signing: HydrangeaRendezvousRecord(
                hostID: identity.hostID,
                signingPublicKey: identity.signingPublicKey,
                generationID: 1,
                sequence: 1,
                issuedAtMilliseconds: Self.now,
                expiresAtMilliseconds: Self.now + 120_000,
                endpoints: [.init(kind: "lan", host: "10.0.0.2", port: 43_763)]),
            with: identity)
        let fetchBody = try JSONEncoder().encode(envelope)
        RendezvousURLProtocol.probe.reset(responses: [
            .init(status: 204),
            .init(status: 200, body: Data(#"{"token":"pair-token","exp":123}"#.utf8)),
            .init(status: 200, body: Data(#"{"revoked":true}"#.utf8)),
            .init(status: 200, body: fetchBody),
            .init(status: 204),
        ])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RendezvousURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let bearer = "\(identity.hostID).host-secret"
        let access = RelayAccess(
            identity: identity,
            baseURL: URL(string: "https://relay.example")!,
            secretStore: RendezvousSecretStore(values: [
                RelayRoomCredentialStore.account: Data(bearer.utf8),
            ]),
            session: session)

        #expect(try await access.publishRendezvous(envelope) == .published)
        let membership = try await access.mintMembership(
            deviceID: "pair-device", purpose: .pair)
        try await access.revokeMembership(deviceID: "revoked-device")
        #expect(try await RelayAccess.fetchRendezvous(
            hostID: identity.hostID,
            membershipToken: "member-token",
            baseURL: URL(string: "https://relay.example")!,
            session: session) == envelope)
        try await access.deleteRendezvous()
        #expect(membership.token == "pair-token")

        let requests = RendezvousURLProtocol.probe.recordedRequests()
        #expect(requests.map(\.httpMethod) == ["PUT", "POST", "POST", "GET", "DELETE"])
        let recordPath = "/v1/relay/rendezvous/\(identity.hostID)"
        #expect(requests.map { $0.url?.path } == [
            recordPath, "/v1/relay/token", "/v1/relay/revoke", recordPath, recordPath,
        ])
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer \(bearer)")
        #expect(try JSONDecoder().decode(
            HydrangeaRendezvousEnvelope.self,
            from: try #require(requests[0].httpBody)) == envelope)
        let mintBody = try #require(requests[1].httpBody)
        let mint = try #require(JSONSerialization.jsonObject(
            with: mintBody) as? [String: String])
        #expect(mint == ["deviceId": "pair-device", "role": "client", "purpose": "pair"])
        let revokeBody = try #require(requests[2].httpBody)
        let revoke = try #require(JSONSerialization.jsonObject(
            with: revokeBody) as? [String: String])
        #expect(revoke == ["deviceId": "revoked-device"])
        #expect(requests[2].value(forHTTPHeaderField: "Authorization") == "Bearer \(bearer)")
        #expect(requests[3].value(forHTTPHeaderField: "Authorization") == "Bearer member-token")
    }
}

private actor RendezvousPublishProbe {
    private var outcomes: [RelayAccess.RendezvousPublishResult]
    private var envelopes: [HydrangeaRendezvousEnvelope] = []
    private var deletes = 0

    init(outcomes: [RelayAccess.RendezvousPublishResult]) { self.outcomes = outcomes }

    func publish(_ envelope: HydrangeaRendezvousEnvelope) -> RelayAccess.RendezvousPublishResult {
        envelopes.append(envelope)
        return outcomes.isEmpty ? .published : outcomes.removeFirst()
    }

    func delete() { deletes += 1 }
    func publishedEnvelopes() -> [HydrangeaRendezvousEnvelope] { envelopes }
    func deleteCount() -> Int { deletes }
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

private final class RendezvousTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var milliseconds: UInt64

    init(_ milliseconds: UInt64) { self.milliseconds = milliseconds }
    func now() -> UInt64 { lock.withLock { milliseconds } }
    func advance(by delta: UInt64) { lock.withLock { milliseconds += delta } }
}

private struct FixedRendezvousDiscovery: PeerDiscovery {
    let values: [PeerEndpoint]
    init(_ values: [PeerEndpoint]) { self.values = values }
    func endpoints(forFingerprint fingerprint: String) async -> [PeerEndpoint] {
        _ = fingerprint
        return values
    }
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

private enum RendezvousTestError: Error { case fetchFailed }

private struct LegacyRendezvousPairedDevice: Codable {
    let deviceID: String
    let label: String
    let staticPublicKey: Data
    let scope: DeviceScope
    let pairedAt: Date
}

private final class RendezvousSecretStore: VerifiedSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data]

    init(values: [String: Data]) { self.values = values }
    func readSecret(service: String?, account: String) -> SecretStoreReadStatus {
        lock.withLock { values[account].map(SecretStoreReadStatus.present) ?? .absent }
    }
    func writeSecret(
        service: String?, account: String, data: Data
    ) -> SecretStoreMutationStatus {
        lock.withLock { values[account] = data }
        return .success
    }
    func removeSecret(service: String?, account: String) -> SecretStoreMutationStatus {
        lock.withLock { values[account] = nil }
        return .success
    }
    func get(service: String?, account: String) -> Data? {
        guard case .present(let data) = readSecret(service: service, account: account) else {
            return nil
        }
        return data
    }
    func set(service: String?, account: String, data: Data) -> Bool {
        writeSecret(service: service, account: account, data: data) == .success
    }
    func remove(service: String?, account: String) {
        _ = removeSecret(service: service, account: account)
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
    func recordedRequests() -> [URLRequest] { lock.withLock { requests } }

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
