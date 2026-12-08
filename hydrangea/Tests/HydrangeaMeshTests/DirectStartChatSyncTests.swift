import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// `ClientMsg.startChatDirect` — the remote surface's own "start a chat here", split out of the
/// shared `startChat` frame by SDK design §7.2(b) so dispatch and remote control stop being told
/// apart by a nil `requestID`, and so the surface gets a rendered outcome instead of silence.
@Suite struct DirectStartChatSyncTests {
    private func paired(
        bridge: FakeSyncBridge, protocolVersion: Int = SyncProtocol.defaultOutboundVersion
    ) async throws -> (SyncHost, SyncClient, EventRecorder) {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore())
        let (clientCh, serverCh) = MemoryChannel.pair()
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "phone-1",
            deviceLabel: "Phone", deviceKind: "ios",
            protocolVersion: protocolVersion)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return (host, client, recorder)
    }

    private func nextChatStarted(_ recorder: EventRecorder) async -> WireChatStarted? {
        let event = await recorder.waitFor {
            if case .chatStarted = $0 { return true } else { return false }
        }
        guard case .chatStarted(let started) = event else { return nil }
        return started
    }

    @Test func directStartRunsTheControlPathAndAnswersWithAnOutcome() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        let (host, client, recorder) = try await paired(bridge: bridge)

        await client.send(.startChatDirect(StartChatRequest(
            projectID: ProjectID(rawValue: "p1"), message: "start here", requestID: "req-1")))
        let started = try #require(await nextChatStarted(recorder))
        #expect(started.requestID == "req-1")
        #expect(started.error == nil)

        // Remote control, NOT dispatch: it went through `startChat`, so it never touched the
        // dispatch-accept gate or the idempotency ledger.
        // The reply already proves the host is done with the frame, so read straight through
        // rather than polling for an emptiness that would just burn the timeout.
        #expect(await bridge.startedChats.map(\.message) == ["start here"])
        #expect(await bridge.acknowledgedDispatchIDs.isEmpty)
        await host.stop()
    }

    @Test func directStartIsCapabilityGated() throws {
        // A host that predates the verb decodes the flag false, so a client never sends it.
        let old = try JSONDecoder().decode(WireCapabilities.self, from: Data("""
            {"canModifyToolInput": true, "allowAlwaysScopes": []}
            """.utf8))
        #expect(old.canStartChatDirect == false)
        #expect(old.canStartChatOnRequestingDevice == false)
        // …and it's independent of the dispatch gate: same reply frame, different feature.
        #expect(old.canAcknowledgeDispatch == false)

        let advertised = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canStartChatDirect: true,
            canStartChatOnRequestingDevice: true)
        let round = try JSONDecoder().decode(
            WireCapabilities.self, from: JSONEncoder().encode(advertised))
        #expect(round.canStartChatDirect)
        #expect(round.canStartChatOnRequestingDevice)
    }

}
