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

    @Test func directStartRendersTheHostsFailure() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        await bridge.setStartChatError(
            WireError(code: .unknownSession, message: "No such project."))
        let (host, client, recorder) = try await paired(bridge: bridge)

        await client.send(.startChatDirect(StartChatRequest(
            projectID: ProjectID(rawValue: "gone"), message: "start here", requestID: "req-2")))
        let started = try #require(await nextChatStarted(recorder))
        #expect(started.requestID == "req-2")
        // The v1 shared frame answered a failed remote start with nothing at all.
        #expect(started.error == "No such project.")
        #expect(started.sessionID == nil)
        #expect(await bridge.startedChats.isEmpty)
        await host.stop()
    }

    /// The v1 arm survives untouched: an old phone still starts a chat with a nil-id `startChat`,
    /// and still hears nothing back.
    @Test func legacyNilRequestIDStillStartsOnAV1Connection() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        let (host, client, recorder) = try await paired(
            bridge: bridge, protocolVersion: SyncProtocol.legacyVersion)

        await client.send(.startChat(StartChatRequest(
            projectID: ProjectID(rawValue: "p1"), message: "legacy")))
        #expect(await poll { await bridge.startedChats }.map(\.message) == ["legacy"])
        await client.send(.listSessions)
        _ = await recorder.waitFor {
            if case .sessionList = $0 { return true } else { return false }
        }
        let answered = await recorder.hasBuffered { (event: SyncClient.Event) in
            if case .chatStarted = event { return true } else { return false }
        }
        #expect(!answered)
        await host.stop()
    }

    /// §7.2(a) on the encode side: v2 refuses to put a nil-id `startChat` on the wire, because on
    /// v2 that verb means dispatch and a dispatch with nothing to correlate can't be acked. v1
    /// still encodes it — that's the legacy arm above.
    @Test func v2EncodingRequiresARequestIDOnStartVerbs() throws {
        let idless = StartChatRequest(projectID: ProjectID(rawValue: "p1"), message: "go")
        let identified = StartChatRequest(
            projectID: ProjectID(rawValue: "p1"), message: "go", requestID: "req-3")

        func encode(_ msg: ClientMsg, _ dialect: HydrangeaWireDialect) throws -> Data {
            try ProtocolJSON.encode(msg, wireDialect: dialect)
        }

        #expect(throws: EncodingError.self) { try encode(.startChat(idless), .v2) }
        #expect(throws: Never.self) { try encode(.startChat(idless), .v1) }
        #expect(throws: Never.self) { try encode(.startChat(identified), .v2) }

        // The direct verb needs the id in EVERY dialect — the id is what makes the reply
        // routable back to the composer that asked.
        #expect(throws: EncodingError.self) { try encode(.startChatDirect(idless), .v1) }
        #expect(throws: EncodingError.self) { try encode(.startChatDirect(idless), .v2) }
        #expect(throws: Never.self) { try encode(.startChatDirect(identified), .v1) }
    }

    /// End to end on a v2 session: the encoder gate means an id-less `startChat` never leaves the
    /// client at all, so the host's "v2 requires a requestID" arm is defense in depth against a
    /// peer that doesn't enforce it — not the path our own code takes.
    @Test func aV2ClientCannotSendAnIDLessStartChat() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        let (host, client, recorder) = try await paired(
            bridge: bridge, protocolVersion: SyncProtocol.version)

        await client.send(.startChat(StartChatRequest(
            projectID: ProjectID(rawValue: "p1"), message: "dropped")))
        // The direct verb is how a v2 client starts a chat here, and it works on the same session.
        await client.send(.startChatDirect(StartChatRequest(
            projectID: ProjectID(rawValue: "p1"), message: "sent", requestID: "req-5")))
        let started = try #require(await nextChatStarted(recorder))
        #expect(started.requestID == "req-5")
        #expect(await poll { await bridge.startedChats }.map(\.message) == ["sent"])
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

    @Test func directStartRoundTripsThroughTheEnvelope() throws {
        let request = StartChatRequest(
            projectID: ProjectID(rawValue: "p1"), message: "go", requestID: "req-4",
            intelligence: IntelligenceLevel.deep.rawValue,
            startOnRequestingDevice: true, purpose: PromptPurpose.frontendImpl.rawValue)
        let msg = ClientMsg.startChatDirect(request)
        for dialect in HydrangeaWireDialect.allCases {
            let cbor = try CBOREncoder(wireDialect: dialect).encode(msg)
            #expect(try CBORDecoder().decode(ClientMsg.self, from: cbor) == msg)
            let json = try ProtocolJSON.encode(msg, wireDialect: dialect)
            #expect(try ProtocolJSON.decode(ClientMsg.self, from: json) == msg)
        }
    }
}
