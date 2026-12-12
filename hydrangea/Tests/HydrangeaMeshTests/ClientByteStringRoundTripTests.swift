import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// OPT-0.1d on a real host connection: a real `SyncHost` (`ConnectionHandler`, the real
/// Welcome and the real frame decode) against the real `SyncClient`, and against a client that
/// predates the capability. The unit-level matrix of old and new peers, with a scripted host, is
/// in `ClientByteStringCapabilityTests`.
@Suite("Client byte strings", .serialized)
struct ClientByteStringRoundTripTests {
    private static let project = UUID(uuidString: "6C8F3D21-4E5A-4B7C-9DAE-1F2A3B4C5D6E")!
    private static let key = try! HydrangeaCrypto.ProjectKey(
        bytes: Data((0..<32).map { UInt8($0) }))

    /// A bridge that does NOT set the bit: the host must announce it by itself.
    private static let bridgeCapabilities = WireCapabilities(
        canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true)

    private static func noise(_ size: Int) -> Data {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        return Data((0..<size).map { _ in
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return UInt8(truncatingIfNeeded: state >> 24)
        })
    }

    private static func chunk() -> TransferChunk {
        TransferChunk(
            transferID: "transfer-1", kind: .backendPayload, chunkIndex: 0, chunkCount: 1,
            sha256: String(repeating: "cd", count: 32), data: noise(TransferChunk.maxDataBytes),
            itemID: "native")
    }

    /// A pipe end that remembers the size of each frame sent into it.
    final class SizeTap: FrameChannel, @unchecked Sendable {
        private let inner: any FrameChannel
        private let lock = NSLock()
        private var sizes: [Int] = []

        init(_ inner: any FrameChannel) { self.inner = inner }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { inner.transport }
        var outboundBacklogBytes: Int? { inner.outboundBacklogBytes }
        var sent: [Int] { lock.withLock { sizes } }
        var largest: Int { sent.max() ?? 0 }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) {
            lock.withLock { sizes.append(frame.count) }
            inner.send(frame)
        }
        func close() { inner.close() }
    }

    /// Reads frames one at a time (a raw client has no `SyncClient` to do it).
    private final class Reader: @unchecked Sendable {
        private var iterator: AsyncStream<Data>.Iterator
        init(_ stream: AsyncStream<Data>) { iterator = stream.makeAsyncIterator() }
        func next() async -> Data? { await iterator.next() }
    }

    private struct Rig {
        let host: SyncHost
        let bridge: FakeSyncBridge
        let listener: ManualListener
        let store: HydrangeaShardStore
        let root: URL
        let shardID: String
        let shard: Data
    }

    /// One host with one 2 MiB shard of noise it can serve.
    private static func makeHost() async throws -> Rig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("client-byte-string-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = HydrangeaShardStore(root: root, keyProvider: { _ in key })
        let plaintext = noise(TransferChunk.maxDataBytes - 64)
        let sealed = try HydrangeaCrypto(projectKey: key).seal(plaintext)
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
        let bridge = FakeSyncBridge(capabilities: bridgeCapabilities, hydrangeaStore: store)
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let listener = ManualListener()
        try await host.start(listener: listener)
        return Rig(
            host: host, bridge: bridge, listener: listener, store: store, root: root,
            shardID: sealed.id, shard: sealed.ciphertext)
    }

    // MARK: new client, new host

    @Test func aWelcomeAnnouncesByteStringsEvenFromABridgeThatDoesNotSetTheBit() async throws {
        let rig = try await Self.makeHost()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        #expect(rig.bridge.capabilities.canReceiveByteStrings == false)

        let (channel, server) = MemoryChannel.pair()
        rig.listener.push(server)
        let pairing = await rig.host.beginPairing()
        let client = SyncClient(
            channel: channel, identity: DeviceIdentity(),
            hostStaticKey: pairing.hostStaticKey, mode: .pair(secret: pairing.pairingSecret),
            deviceID: "phone", deviceLabel: "phone")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let ready = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        await client.disconnect()
        await rig.host.stop()
        guard case .ready(let welcome) = ready else { Issue.record("no welcome"); return }
        // On the wire, as the client decoded it: the host stamped it after the bridge answered.
        #expect(welcome.capabilities.canReceiveByteStrings)
        #expect(welcome.capabilities.canServeHydrangea)
    }

    @Test func aTwoMiBTransferChunkAndAShardRoundTripCompactAndUnderTheRelayCap() async throws {
        let rig = try await Self.makeHost()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let (clientChannel, server) = MemoryChannel.pair()
        let clientTap = SizeTap(clientChannel)
        let hostTap = SizeTap(server)
        rig.listener.push(hostTap)
        let pairing = await rig.host.beginPairing()
        // A mac (a transfer source), advertising that it reads byte strings too.
        let client = SyncClient(
            channel: clientTap, identity: DeviceIdentity(),
            hostStaticKey: pairing.hostStaticKey, mode: .pair(secret: pairing.pairingSecret),
            deviceID: "mac-source", deviceLabel: "source", deviceKind: PeerKind.mac.rawValue,
            clientCaps: WireClientCapabilities(
                mesh: 1, canHost: true, canRunAgents: true, canReceiveByteStrings: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        let beforeSending = clientTap.sent.count

        // Client to host.
        #expect(await client.send(.transferChunk(Self.chunk())) == .sent)
        let arrived = await poll(timeout: .seconds(20)) {
            await rig.bridge.transferCalls.contains("chunk") ? [true] : []
        }
        #expect(!arrived.isEmpty, "the host did not decode the compact chunk")
        let chunkFrame = try #require(clientTap.sent.dropFirst(beforeSending).first)

        // Host to client.
        await client.send(.fetchHydrangeaShards(HydrangeaBlobsFetch(
            requestID: "fetch-1", projectUUID: Self.project, ids: [rig.shardID])))
        let isShard: @Sendable (SyncClient.Event) -> Bool = {
            if case .hydrangeaShardData = $0 { return true } else { return false }
        }
        let gotShard = await poll(timeout: .seconds(20)) {
            await recorder.hasBuffered(isShard) ? [true] : []
        }
        #expect(!gotShard.isEmpty)
        if case .hydrangeaShardData(let data) = await recorder.waitFor(isShard) {
            #expect(data.blob == rig.shard)
        }
        await client.disconnect()
        await rig.host.stop()

        let size = Double(TransferChunk.maxDataBytes)
        // Compact both ways: about one byte per byte (an integer array is about 1.9 times that).
        #expect(Double(chunkFrame) < size * 1.01, "client frame \(chunkFrame) for \(Int(size)) bytes")
        #expect(Double(hostTap.largest) < size * 1.01, "host frame \(hostTap.largest) for \(Int(size)) bytes")
        // Under the relay's message cap (`WireFraming.maxFrameSize + 64` on the Linux transport).
        #expect(chunkFrame <= WireFraming.maxFrameSize + 64)
        #expect(hostTap.largest <= WireFraming.maxFrameSize + 64)
    }

    // MARK: old client, new host

    @Test func aClientThatPredatesTheCapabilityStillSendsIntegerArraysAndTheHostReadsThem() async throws {
        // The host has decoded both forms since the decoder learned byte strings
        // (`CBORBulkByteStringTests`, `CBORByteStringCorpusTests`); a client that never reads the
        // bit seals `Data` as integer arrays with the plain `seal`. Its chunk must still land, and
        // the Welcome it receives must be one it can read (the new key is optional).
        let rig = try await Self.makeHost()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        let (channel, server) = MemoryChannel.pair()
        rig.listener.push(server)
        let pairing = await rig.host.beginPairing()
        let identity = DeviceIdentity()
        let reader = Reader(channel.frames())
        let version = SyncProtocol.legacyVersion
        let dialect = HydrangeaWireDialect(protocolVersion: version)!

        channel.send(try CBOREncoder().encode(HandshakePreamble(
            protocolVersion: version, mode: .pair, deviceID: "old-mac")))
        let driver = NoiseSession.makeInitiator(
            identity: identity, hostStaticKey: pairing.hostStaticKey, psk: pairing.pairingSecret)
        while !driver.isComplete {
            if driver.isMyTurnToWrite {
                channel.send(try driver.write())
            } else {
                _ = try driver.read(try #require(await reader.next()))
            }
        }
        let session = try driver.session()
        channel.send(try session.seal(
            ClientMsg.hello(Hello(
                protocolVersion: version, deviceID: "old-mac", deviceLabel: "old",
                signingPublicKey: identity.signingPublicKey, scopeClaim: .control,
                deviceKind: PeerKind.mac.rawValue,
                clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))),
            wireDialect: dialect))
        guard case .welcome(let welcome) = try session.open(
            HostMsg.self, from: try #require(await reader.next()))
        else { Issue.record("expected a welcome"); return }
        #expect(welcome.protocolVersion == version)

        // Integer arrays, as every client sent before this change.
        let frame = try session.seal(ClientMsg.transferChunk(Self.chunk()), wireDialect: dialect)
        #expect(Double(frame.count) > Double(TransferChunk.maxDataBytes) * 1.8)
        channel.send(frame)
        let arrived = await poll(timeout: .seconds(20)) {
            await rig.bridge.transferCalls.contains("chunk") ? [true] : []
        }
        #expect(!arrived.isEmpty, "the host did not decode the integer-array chunk")
        channel.close()
        await rig.host.stop()
    }
}
