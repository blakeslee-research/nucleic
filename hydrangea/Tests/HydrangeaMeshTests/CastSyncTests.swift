import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Mesh casting over the real loopback pipe (Noise + CBOR): subscribe → catch-up serve,
/// live fanout gating, and echo suppression.
@Suite struct CastSyncTests {
    private let originA = String(repeating: "aa", count: 32)

    private func makeCast(_ seq: UInt64, origin: String? = nil, channel: String = "activity") -> WireCast {
        WireCast(
            originHostID: origin ?? originA, channel: channel, castSeq: seq, mode: .stream,
            typeID: "t.v1", payload: Data([UInt8(truncatingIfNeeded: seq)]),
            sentAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    private func castingBridge() -> FakeSyncBridge {
        FakeSyncBridge(capabilities: WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canCast: true))
    }

    /// Pair one client (optionally cast-capable) against a casting host.
    private func makePaired(
        bridge: FakeSyncBridge, deviceID: String, canCast: Bool
    ) async throws -> (host: SyncHost, client: SyncClient, recorder: EventRecorder) {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID,
            deviceLabel: "Device \(deviceID)",
            clientCaps: canCast ? WireClientCapabilities(mesh: 1, canCast: true) : nil)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (host, client, recorder)
    }

    @Test func castSubscribeServesCatchUpWithTheClientCursor() async throws {
        let bridge = castingBridge()
        let batch = CastCatchUp(
            originHostID: originA, channel: "activity", mode: .stream, batchIndex: 0,
            casts: [makeCast(5), makeCast(6)], complete: true, tipSeq: 6)
        await bridge.setCastCatchUp(
            tips: [CastTip(originHostID: originA, channel: "activity", mode: .stream, tipSeq: 6, floorSeq: 1)],
            batches: ["\(originA)/activity": [batch]])
        let (host, client, recorder) = try await makePaired(
            bridge: bridge, deviceID: "iphone-1", canCast: true)

        await client.send(.castSubscribe(CastSubscribe(
            cursors: [CastCursor(originHostID: originA, channel: "activity", afterSeq: 4)])))
        let event = await recorder.waitFor {
            if case .castCatchUp = $0 { return true } else { return false }
        }
        guard case .castCatchUp(let received) = event else {
            Issue.record("no castCatchUp"); return
        }
        #expect(received == batch)
        // The handler threaded the client's cursor through to the bridge.
        let requests = await poll { await bridge.castCatchUpRequests }
        #expect(requests.first?.afterSeq == 4)

        // Live fanout reaches the subscriber.
        await bridge.push(.casts([makeCast(7)]))
        let live = await recorder.waitFor {
            if case .casts = $0 { return true } else { return false }
        }
        guard case .casts(let liveBatch) = live else { Issue.record("no live casts"); return }
        #expect(liveBatch.casts.map(\.castSeq) == [7])
        await host.stop()
    }

}
