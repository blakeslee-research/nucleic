import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// The `v2Emit` kill switch on the host side (runbook §5.2): a host whose switch is explicitly off
/// refuses a v2 preamble before any Noise traffic, so a v2 dialer redials at v1. With no setting —
/// the shipped default — the host still accepts both dialects, exactly as before the cutover.
@Suite struct HydrangeaCutoverHostSwitchTests {
    private func dial(
        refusesV2Offers: Bool, protocolVersion: Int
    ) async throws -> (SyncHost, SyncClient, EventRecorder) {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []),
            store: InMemoryPairedDeviceStore(), refusesV2Offers: refusesV2Offers)
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "phone-1",
            deviceLabel: "Phone", deviceKind: "ios", protocolVersion: protocolVersion)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        return (host, client, recorder)
    }

    private func outcome(_ recorder: EventRecorder) async -> SyncClient.Event {
        await recorder.waitFor { event in
            switch event {
            case .ready, .closed: return true
            default: return false
            }
        }
    }

    @Test func aSwitchDownHostRefusesAV2Offer() async throws {
        let (host, client, recorder) = try await dial(
            refusesV2Offers: true, protocolVersion: SyncProtocol.version)
        guard case .closed = await outcome(recorder) else {
            Issue.record("a switch-down host admitted a v2 offer")
            await host.stop()
            return
        }
        // Refused in the handshake stage, which is exactly what arms the dialer's v1 redial.
        #expect(await client.shouldRetryAtLegacyVersion())
        await host.stop()
    }

    @Test func aSwitchDownHostStillAdmitsV1() async throws {
        let (host, _, recorder) = try await dial(
            refusesV2Offers: true, protocolVersion: SyncProtocol.legacyVersion)
        guard case .ready(let welcome) = await outcome(recorder) else {
            Issue.record("a switch-down host refused a v1 offer")
            await host.stop()
            return
        }
        #expect(welcome.protocolVersion == SyncProtocol.legacyVersion)
        await host.stop()
    }

    @Test func aSwitchUpHostAcceptsAV2Offer() async throws {
        let (host, _, recorder) = try await dial(
            refusesV2Offers: false, protocolVersion: SyncProtocol.version)
        guard case .ready(let welcome) = await outcome(recorder) else {
            Issue.record("a switch-up host refused a v2 offer")
            await host.stop()
            return
        }
        #expect(welcome.protocolVersion == SyncProtocol.version)
        await host.stop()
    }
}
