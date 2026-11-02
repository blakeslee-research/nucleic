import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// The byte-string wire form on a real host connection: a client whose `Hello` advertised
/// `canReceiveByteStrings` gets every `Data` in its frames as a CBOR byte string
/// (`CBOREncoder.Options.dataAsByteString`); any other client gets `Data`'s integer array, ~1.9×
/// for sealed bytes. Both get the same bytes back.
@Suite("Byte-string wire gate", .serialized)
struct ByteStringWireGateTests {
    private static let project = UUID(uuidString: "5B7E2C10-3D4F-4A6B-8C9D-0E1F2A3B4C5D")!
    private static let key = try! HydrangeaCrypto.ProjectKey(
        bytes: Data((0..<32).map { UInt8($0) }))

    @Test func everyPeerClientDialAdvertisesTheCapability() {
        let config = PeerClient.Config(deviceID: "mac-a", deviceLabel: "Mac A")
        #expect(config.clientCaps.canReceiveByteStrings)
        #expect(config.clientCaps(hydrangeaStorage: nil).canReceiveByteStrings)
        // A protocol-only client keeps the honest default.
        #expect(!WireClientCapabilities(mesh: 1).canReceiveByteStrings)
    }

    @Test func onlyAClientThatAdvertisedTheBitGetsByteStrings() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("byte-string-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaShardStore(root: root, keyProvider: { _ in Self.key })
        // One 64 KiB shard, sealed like any other, so its ciphertext is uniform bytes.
        let plaintext = Data((0..<(64 * 1024)).map { _ in UInt8.random(in: .min ... .max) })
        let sealed = try HydrangeaCrypto(projectKey: Self.key).seal(plaintext)
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: Self.project)

        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true),
            hydrangeaStore: store)
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let listener = ManualListener()
        try await host.start(listener: listener)

        /// Fetches the shard over a fresh connection: what arrived, and the largest frame the
        /// host sealed to this client.
        func fetchShard(
            as deviceID: String, caps: WireClientCapabilities
        ) async -> (blob: Data?, largestFrame: Int) {
            let (channel, server) = MemoryChannel.pair()
            let tap = FrameSizeTap(server)
            listener.push(tap)
            let pairing = await host.beginPairing()
            let client = SyncClient(
                channel: channel, identity: DeviceIdentity(),
                hostStaticKey: pairing.hostStaticKey, mode: .pair(secret: pairing.pairingSecret),
                deviceID: deviceID, deviceLabel: deviceID, clientCaps: caps)
            let recorder = EventRecorder()
            await recorder.consume(client.start())
            _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
            await client.send(.fetchHydrangeaShards(HydrangeaBlobsFetch(
                requestID: "fetch-\(deviceID)", projectUUID: Self.project, ids: [sealed.id])))
            let isShardData: @Sendable (SyncClient.Event) -> Bool = {
                if case .hydrangeaShardData = $0 { return true } else { return false }
            }
            let arrived = await poll(timeout: .seconds(10)) {
                await recorder.hasBuffered(isShardData) ? [true] : []
            }
            var blob: Data?
            if !arrived.isEmpty,
                case .hydrangeaShardData(let data) = await recorder.waitFor(isShardData)
            {
                blob = data.blob
            }
            await client.disconnect()
            return (blob, tap.largestFrame)
        }

        let legacy = await fetchShard(as: "legacy-mac", caps: WireClientCapabilities(mesh: 1))
        let capable = await fetchShard(
            as: "capable-mac", caps: WireClientCapabilities(mesh: 1, canReceiveByteStrings: true))
        await host.stop()

        #expect(legacy.blob == sealed.ciphertext)
        #expect(capable.blob == sealed.ciphertext)
        let size = Double(sealed.ciphertext.count)
        // The shard frame is the largest either connection carries: the blob, its envelope and
        // the Noise tag.
        #expect(Double(capable.largestFrame) >= size)
        #expect(
            Double(capable.largestFrame) <= size * 1.01,
            "byte-string frame \(capable.largestFrame) for a \(Int(size))-byte blob")
        #expect(
            Double(legacy.largestFrame) / size > 1.85,
            "integer-array frame \(legacy.largestFrame) for a \(Int(size))-byte blob")
    }
}

/// The host end of a pipe that remembers the largest frame the host sealed into it.
private final class FrameSizeTap: FrameChannel, @unchecked Sendable {
    private let inner: any FrameChannel
    private let lock = NSLock()
    private var largest = 0

    init(_ inner: any FrameChannel) { self.inner = inner }

    var peerDescription: String { inner.peerDescription }
    var transport: SyncTransportHint? { inner.transport }
    var outboundBacklogBytes: Int? { inner.outboundBacklogBytes }
    var largestFrame: Int { lock.withLock { largest } }
    func frames() -> AsyncStream<Data> { inner.frames() }
    func send(_ frame: Data) {
        lock.withLock { largest = max(largest, frame.count) }
        inner.send(frame)
    }
    func close() { inner.close() }
}
