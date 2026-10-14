import Foundation
import HydrangeaProtocol
import HydrangeaTestSupport
import Testing

@testable import HydrangeaCore
@testable import HydrangeaMesh

/// C3's first-ranked risk (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.3, §8): heads decode
/// all-or-nothing, so one `trace` head sent to a peer that predates the stream kind fails that
/// peer's whole heads exchange for the project. `ConnectionHandler` must drop trace heads from
/// heads replies and head-advanced pushes to every peer that did not advertise
/// `canServeHydrangeaTrace`, and pass them to one that did.
@Suite("Hydrangea trace heads filter", .serialized)
struct HydrangeaTraceHeadsFilterTests {
    private let projectUUID = UUID(uuidString: "C3C3C3C3-0000-4000-8000-00000000C3C3")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    private func makeStore() throws -> HydrangeaShardStore {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-trace-filter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return HydrangeaShardStore(root: root, keyProvider: { [key] _ in key })
    }

    @discardableResult
    private func seed(
        _ store: HydrangeaShardStore, stream: HydrangeaStreamKind, payloadKind: HydrangeaPayloadKind,
        seq: UInt64 = 1
    ) async throws -> HydrangeaHead {
        let sealed = try crypto.seal(Data("\(stream.rawValue)-\(seq)".utf8))
        try await store.putShard(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let manifest = HydrangeaManifest(
            project: .init(uuid: projectUUID), stream: stream, sessionID: "s1",
            ownerDeviceID: "owner", ownerGeneration: 1, snapshotSeq: seq,
            payloadKind: payloadKind,
            shards: [.init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))],
            createdAtMs: seq)
        let sealedManifest = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealedManifest.ciphertext, expectedID: sealedManifest.id,
            projectUUID: projectUUID)
        let head = manifest.head(manifestID: sealedManifest.id)
        try await store.advanceHead(head)
        return head
    }

    private func makePaired(
        store: HydrangeaShardStore, clientCaps: WireClientCapabilities
    ) async throws -> (
        host: SyncHost, bridge: FakeSyncBridge, client: SyncClient, recorder: EventRecorder
    ) {
        let bridge = FakeSyncBridge(
            capabilities: WireCapabilities(
                canModifyToolInput: true, allowAlwaysScopes: [], canServeHydrangea: true),
            hydrangeaStore: store)
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "mirror-1",
            deviceLabel: "Mirror Mac", clientCaps: clientCaps)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        // The host's broadcast pump holds it weakly, so the caller keeps it alive.
        return (host, bridge, client, recorder)
    }

    private func fetchHeads(
        _ client: SyncClient, _ recorder: EventRecorder, requestID: String
    ) async -> HydrangeaHeadsReply? {
        await client.send(.fetchHydrangeaHeads(
            HydrangeaHeadsFetch(requestID: requestID, projectUUID: projectUUID)))
        let event = await recorder.waitFor {
            if case .hydrangeaHeads(let reply) = $0 { return reply.requestID == requestID }
            return false
        }
        guard case .hydrangeaHeads(let reply) = event else { return nil }
        return reply
    }

    @Test func aPeerWithoutTheCapabilityNeverReceivesATraceHead() async throws {
        let store = try makeStore()
        let history = try await seed(store, stream: .history, payloadKind: .gitPack)
        let trace = try await seed(store, stream: .trace, payloadKind: .traceSegment)
        let (_, _, client, recorder) = try await makePaired(
            store: store, clientCaps: WireClientCapabilities(canMirrorHydrangea: true))

        let reply = try #require(await fetchHeads(client, recorder, requestID: "old"))
        #expect(reply.heads.map(\.manifestID) == [history.manifestID])
        #expect(!reply.heads.contains { $0.key.stream == .trace })

        // A decoder built from the pre-C3 stream enum reads every reply this build sends it…
        let wire = try CBOREncoder().encode(reply)
        let old = try CBORDecoder().decode(PreC3HeadsReply.self, from: wire)
        #expect(old.heads.map(\.manifestID) == [history.manifestID])
        // …and would have failed the whole reply, `history` included, had the trace head leaked.
        let leaked = HydrangeaHeadsReply(requestID: "old", heads: [history, trace])
        #expect(throws: (any Error).self) {
            try CBORDecoder().decode(PreC3HeadsReply.self, from: CBOREncoder().encode(leaked))
        }
    }

    @Test func aPeerWithTheCapabilityReceivesTraceHeads() async throws {
        let store = try makeStore()
        let history = try await seed(store, stream: .history, payloadKind: .gitPack)
        let trace = try await seed(store, stream: .trace, payloadKind: .traceSegment)
        let (_, _, client, recorder) = try await makePaired(
            store: store,
            clientCaps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true,
                canServeHydrangeaTrace: true))

        let reply = try #require(await fetchHeads(client, recorder, requestID: "new"))
        #expect(Set(reply.heads) == [history, trace])
        // A capable reader round-trips the list, trace head and all.
        let wire = try CBOREncoder().encode(reply)
        #expect(try CBORDecoder().decode(HydrangeaHeadsReply.self, from: wire) == reply)
    }

    @Test func pushesFilterTraceHeadsTheSameWay() async throws {
        let store = try makeStore()
        let history = try await seed(store, stream: .history, payloadKind: .gitPack)
        let trace = try await seed(store, stream: .trace, payloadKind: .traceSegment)

        let old = try await makePaired(
            store: store, clientCaps: WireClientCapabilities(canMirrorHydrangea: true))
        await old.bridge.push(.hydrangeaHeadAdvanced(trace))
        await old.bridge.push(.hydrangeaHeadAdvanced(history))
        let first = await old.recorder.waitFor {
            if case .hydrangeaHeadAdvanced = $0 { return true }
            return false
        }
        guard case .hydrangeaHeadAdvanced(let pushed) = first else { return }
        // Ordered delivery: the history push arriving first means the trace push was dropped.
        #expect(pushed.manifestID == history.manifestID)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !old.recorder.hasBuffered {
            if case .hydrangeaHeadAdvanced(let head) = $0 { return head.key.stream == .trace }
            return false
        })

        let new = try await makePaired(
            store: store,
            clientCaps: WireClientCapabilities(
                canMirrorHydrangea: true, canReadHydrangeaWriterHeads: true,
                canServeHydrangeaTrace: true))
        await new.bridge.push(.hydrangeaHeadAdvanced(trace))
        let event = await new.recorder.waitFor {
            if case .hydrangeaHeadAdvanced = $0 { return true }
            return false
        }
        guard case .hydrangeaHeadAdvanced(let received) = event else { return }
        #expect(received == trace)
        withExtendedLifetime((old.host, new.host)) {}
    }

    @Test func theFilterRemovesExactlyTheTraceHeads() {
        let make = { (stream: HydrangeaStreamKind, id: String) in
            HydrangeaHead(
                key: HydrangeaStreamKey(projectUUID: projectUUID, stream: stream, sessionID: "s"),
                manifestID: id, ownerGeneration: 1, snapshotSeq: 1)
        }
        let heads = [
            make(.history, "h"), make(.trace, "t1"), make(.nativeTranscript, "n"),
            make(.trace, "t2"), make(.worktreeSnapshot, "w"), make(.lock, "l"),
        ]
        #expect(HydrangeaTraceHeads.visible(heads, peerServesTrace: false).map(\.manifestID)
            == ["h", "n", "w", "l"])
        #expect(HydrangeaTraceHeads.visible(heads, peerServesTrace: true) == heads)
        #expect(!HydrangeaTraceHeads.mayPush(heads[1], peerServesTrace: false))
        #expect(HydrangeaTraceHeads.mayPush(heads[1], peerServesTrace: true))
        #expect(HydrangeaTraceHeads.mayPush(heads[0], peerServesTrace: false))
    }
}

// A test-local copy of the heads reply as a pre-C3 build decodes it: the stream enum without
// `trace`, decoded strictly, exactly as the shipped `HydrangeaStreamKind` was.
private enum PreC3StreamKind: String, Decodable {
    case worktreeSnapshot, history, nativeTranscript, lock
}

private struct PreC3StreamKey: Decodable {
    let projectUUID: UUID
    let stream: PreC3StreamKind
    let sessionID: String?
}

private struct PreC3Head: Decodable {
    let key: PreC3StreamKey
    let manifestID: String
    let ownerGeneration: UInt64
    let snapshotSeq: UInt64
}

private struct PreC3HeadsReply: Decodable {
    let requestID: String
    let heads: [PreC3Head]
}
