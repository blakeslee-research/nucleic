import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@testable import HydrangeaNode

@Suite("HydrangeaNode Relay revocation", .serialized)
struct HydrangeaRendezvousRevocationTests {
    @Test("device removal revokes admission and a revoke failure cannot block its tombstone")
    func removeDeviceRevokesBestEffort() async {
        let device = nodeTestDevice(id: "revoked-device")
        let fixture = NodeRendezvousRevocationFixture(
            devices: [device], failingRevocations: [device.deviceID])
        let node = fixture.makeNode()
        await node.start()

        #expect(await node.revokePairedDevice(id: device.deviceID))
        #expect(await fixture.store.device(device.deviceID) == nil)
        #expect(await fixture.store.isTombstoned(device.deviceID))
        #expect(fixture.probe.revokedDeviceIDs() == [device.deviceID])
        let log = await node.diagnostics.logSnapshot()
        #expect(log.contains {
            $0.subsystem == .server
                && $0.message.contains("relay membership revoke failed for \(device.deviceID)")
        })

        await node.stop()
    }

    @Test("device removal is durable before a stalled relay revoke")
    func removeDeviceTombstonesBeforeStalledRevocation() async {
        let device = nodeTestDevice(id: "stalled-device")
        let fixture = NodeRendezvousRevocationFixture(
            devices: [device], hangingRevocations: [device.deviceID])
        let node = fixture.makeNode()
        await node.start()

        let operation = Task { await node.revokePairedDevice(id: device.deviceID) }
        await fixture.probe.waitUntilRevokedCount(1)
        #expect(await fixture.store.device(device.deviceID) == nil)
        #expect(await fixture.store.isTombstoned(device.deviceID))

        operation.cancel()
        #expect(await operation.value)
        await node.stop()
    }

    @Test("leave mesh revokes every completed local tombstone")
    func leaveMeshRevokesEveryDevice() async {
        let devices = [nodeTestDevice(id: "mac-b"), nodeTestDevice(id: "mac-a")]
        let fixture = NodeRendezvousRevocationFixture(devices: devices)
        let node = fixture.makeNode()
        await node.start()

        #expect(await node.leaveMesh() == ["mac-a", "mac-b"])
        #expect(Set(fixture.probe.revokedDeviceIDs()) == ["mac-a", "mac-b"])
        #expect(Set(await fixture.store.tombstones().map(\.deviceID)) == ["mac-a", "mac-b"])
        #expect(await fixture.store.all().isEmpty)

        await node.stop()
    }

    @Test("leave mesh durably tombstones the full batch before its first stalled revoke")
    func leaveMeshTombstonesTheBatchBeforeStalledRevocation() async {
        let devices = [nodeTestDevice(id: "mac-b"), nodeTestDevice(id: "mac-a")]
        let fixture = NodeRendezvousRevocationFixture(
            devices: devices, hangingRevocations: ["mac-a"])
        let node = fixture.makeNode()
        await node.start()

        let operation = Task { await node.leaveMesh() }
        await fixture.probe.waitUntilRevokedCount(1)
        #expect(Set(await fixture.store.tombstones().map(\.deviceID)) == ["mac-a", "mac-b"])
        #expect(await fixture.store.all().isEmpty)

        operation.cancel()
        #expect(await operation.value == ["mac-a", "mac-b"])
        await node.stop()
    }
}

private final class NodeRendezvousRevocationFixture: @unchecked Sendable {
    let store: InMemoryPairedDeviceStore
    let probe = NodeRendezvousRevocationHTTPProbe()

    private let identity = DeviceIdentity()
    private let delegate = NodeTestHostDelegate()
    private let roomSocket = NodeTestRelayRoomSocket()
    private let secretStore: NodeTestVerifiedSecretStore
    private let session: URLSession

    init(
        devices: [PairedDevice], failingRevocations: Set<String> = [],
        hangingRevocations: Set<String> = []
    ) {
        store = InMemoryPairedDeviceStore(seed: devices)
        secretStore = NodeTestVerifiedSecretStore(values: [
            RelayRoomCredentialStore.account:
                Data("\(identity.hostID).host-secret".utf8),
        ])
        probe.reset(
            failingRevocations: failingRevocations,
            hangingRevocations: hangingRevocations)
        NodeRendezvousRevocationURLProtocol.install(probe)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NodeRendezvousRevocationURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    deinit { session.invalidateAndCancel() }

    func makeNode() -> HydrangeaNode {
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: delegate,
            hostControl: delegate)
        dependencies.identityLoader = HydrangeaNodeIdentityLoader(load: { [identity] in identity })
        dependencies.pairedStoreFactory = HydrangeaPairedStoreFactory(
            makeStore: { [store] _ in store },
            resetStore: { _, store in
                for device in await store.all() { await store.remove(device.deviceID) }
                for tombstone in await store.tombstones() {
                    await store.removeTombstone(tombstone.deviceID)
                }
            })
        dependencies.pairedStoreURL = nil
        dependencies.relayFactory = HydrangeaRelayFactory {
            [identity, secretStore, session, roomSocket] _, _, _ in
            let listener = RelayListener(
                dial: { roomSocket },
                retryDelay: { _ in .seconds(3_600) },
                watchdogInterval: .seconds(3_600))
            return HydrangeaRelayCandidate(
                access: RelayAccess(
                    identity: identity,
                    baseURL: URL(string: "https://rendezvous-revocation.example")!,
                    secretStore: secretStore,
                    session: session),
                listener: listener,
                initialFailure: nil,
                mintMembership: { deviceID in
                    WireRelayMembership(roomID: identity.hostID, token: "token-\(deviceID)")
                })
        }
        dependencies.persistenceRuntime = .nodeTest
        dependencies.durabilityRuntimeFactory = .nodeTestInert
        return HydrangeaNode(
            uncheckedForTesting: NodeTestRuntime.configuration(enabled: [.relay]),
            delegates: .init(
                host: delegate,
                durability: NodeTestEmptyDurabilityDataSource(),
                dispatch: nil),
            serverDependencies: dependencies)
    }
}

private final class NodeRendezvousRevocationURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var currentProbe: NodeRendezvousRevocationHTTPProbe?

    static func install(_ probe: NodeRendezvousRevocationHTTPProbe) {
        lock.withLock { currentProbe = probe }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let status: Int? = Self.lock.withLock {
            guard let probe = Self.currentProbe else { return 500 }
            return probe.consume(request)
        }
        guard let status else { return }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class NodeRendezvousRevocationHTTPProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var failingRevocations: Set<String> = []
    private var hangingRevocations: Set<String> = []
    private var revoked: [String] = []

    func reset(
        failingRevocations: Set<String>, hangingRevocations: Set<String>
    ) {
        lock.withLock {
            self.failingRevocations = failingRevocations
            self.hangingRevocations = hangingRevocations
            revoked = []
        }
    }

    func consume(_ original: URLRequest) -> Int? {
        let request = Self.materializingBody(in: original)
        guard request.url?.path == "/v1/relay/revoke", request.httpMethod == "POST",
              let body = request.httpBody,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: String],
              let deviceID = object["deviceId"]
        else { return 204 }
        return lock.withLock {
            revoked.append(deviceID)
            if hangingRevocations.contains(deviceID) { return nil }
            return failingRevocations.contains(deviceID) ? 500 : 200
        }
    }

    func revokedDeviceIDs() -> [String] { lock.withLock { revoked } }

    func waitUntilRevokedCount(_ count: Int) async {
        while revokedDeviceIDs().count < count { await Task.yield() }
    }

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
