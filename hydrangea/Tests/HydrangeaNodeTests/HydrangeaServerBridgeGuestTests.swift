import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTransfer
@testable import HydrangeaMesh
@testable import HydrangeaNode

/// T3 (tenancy plan §7.1.2 table F, the critic's row; part T-B): the node's server bridge adapter
/// is the backstop for every forward that carries the sender. `ConnectionHandler` refuses a guest
/// first; these tests call the committed server's real adapter directly, as a connection would
/// after a gate that let the guest through, and check that a guest pin is refused with G2 before
/// the node or the host bridge acts, while a member at the same scope passes.
@Suite("T3: the server bridge adapter refuses guest senders", .serialized)
struct HydrangeaServerBridgeGuestTests {
    private static let refusal = "not available to guests on this build"
    private static let startRefusal = "guest starts are not accepted on this build"

    private static func refusedLine(_ pin: PairedDevice, _ verb: String) -> String {
        "mesh: guest \(pin.deviceID.prefix(8)) refused \(verb): "
    }

    private static func log(_ fixture: SDKGuestFixture) async -> [String] {
        await fixture.node.diagnostics.logSnapshot().map(\.message)
    }

    private static func logged(
        _ fixture: SDKGuestFixture, _ pin: PairedDevice, _ verb: String
    ) async -> Bool {
        await log(fixture).contains { $0.hasPrefix(refusedLine(pin, verb)) }
    }

    @Test("A guest's credential revocation records no tombstone and broadcasts nothing")
    func credentialRevocationFromAGuestLandsNothing() async throws {
        let fixture = try await SDKGuestFixture.start()
        let generation = try #require(await fixture.node.currentCommittedServer()?.generationID)
        // Not `#require`d: the node test runtime's persistence never verifies the credential
        // tombstone document, so the read answers nil here; equality with the earlier read still
        // catches a tombstone landed (and the broadcast count and G2 line carry the proof).
        let before = await fixture.node.hostCredentialTombstones(generationID: generation)
        let broadcastsBefore = fixture.adapter.recordedNodeBroadcastCount()
        let stone = CredentialTombstone(
            kind: .claudeOAuth, deletedAt: Date(timeIntervalSince1970: 1_800_000_000),
            originDeviceID: fixture.guestDeclaringMac.deviceID)

        await fixture.adapter.receiveCredentialRevocation(
            [stone], from: fixture.guestDeclaringMac.deviceID)

        #expect(await fixture.node.hostCredentialTombstones(generationID: generation) == before)
        #expect(fixture.adapter.recordedNodeBroadcastCount() == broadcastsBefore)
        #expect(await Self.logged(fixture, fixture.guestDeclaringMac, "credentialRevoke"))
        await fixture.node.stop()
    }

    @Test("A guest's acknowledged and direct starts are refused before dispatch")
    func startsFromAGuestAreRefused() async throws {
        let dispatch = FakeDispatchDelegate(runResult: WireChatStarted(
            requestID: "ignored", sessionID: SessionID(rawValue: "should-not-happen")))
        let fixture = try await SDKGuestFixture.start(dispatchDelegate: dispatch)
        let request = StartChatRequest(
            projectID: ProjectID(rawValue: "project-local"), message: "hi", requestID: "start-1")

        let acknowledged = await fixture.adapter.startChatAcknowledged(
            request, requestID: "start-1", from: fixture.guestDeclaringMac.deviceID)
        #expect(acknowledged == WireChatStarted(requestID: "start-1", error: Self.startRefusal))
        let direct = await fixture.adapter.startChatDirect(
            request, requestID: "start-2", from: fixture.headlessGuest.deviceID)
        #expect(direct == WireChatStarted(requestID: "start-2", error: Self.startRefusal))
        #expect(await dispatch.recordedRunCallCount() == 0)
        #expect(await fixture.runtime.delegate.directStarts().isEmpty)
        #expect(await Self.logged(fixture, fixture.guestDeclaringMac, "startChat"))
        #expect(await Self.logged(fixture, fixture.headlessGuest, "startChatDirect"))

        let member = await fixture.adapter.startChatAcknowledged(
            request, requestID: "start-3", from: fixture.member.deviceID)
        #expect(member.error != Self.startRefusal)
        // The member's start reached the dispatch delegate; the guests' never did.
        #expect(await dispatch.recordedRunCallCount() == 1)
        #expect(!(await Self.logged(fixture, fixture.member, "startChat")))
        await fixture.node.stop()
    }

    @Test("A guest's agent login, app request, app events and typing never reach the host")
    func hostForwardsFromAGuestAreRefused() async throws {
        let fixture = try await SDKGuestFixture.start()
        let guest = fixture.headlessGuest
        let peer = SyncAppMessagePeer(
            deviceID: guest.deviceID, deviceName: guest.label, grantedScope: guest.scope)

        let sent = SDKGuestReplies()
        await fixture.adapter.beginAgentLogin(
            WireAgentLoginBegin(requestID: "login-1", provider: .claude),
            from: guest.deviceID, send: { await sent.record($0) })
        #expect(await sent.contains(.error(WireError(code: .unauthorized, message: Self.refusal))))

        await #expect(throws: WireError(code: .unauthorized, message: Self.refusal)) {
            try await fixture.adapter.handleAppRequest(
                SyncAppMessage(namespace: "com.example.app", body: .null), from: peer)
        }

        // A guest's app event stream finishes without forwarding anything. (Since T3 finding 6 the
        // host's stream is asked for synchronously, as for a member, and dropped by the relay.)
        var received = 0
        for await _ in fixture.adapter.appEvents(for: peer) { received += 1 }
        #expect(received == 0)

        await fixture.adapter.receiveComposerTyping(
            WireComposerTyping(sessionID: SessionID(rawValue: "s"), text: "x", active: true),
            from: guest.deviceID)
        await fixture.adapter.receiveIntelligenceResult(
            WireIntelligenceResult(id: "r"), from: guest.deviceID)
        let enrolled = SDKGuestReplies()
        await fixture.adapter.intelligenceWorkerConnected(
            deviceID: guest.deviceID, connectionID: "c1",
            profile: IntelligenceWorkerProfile(deviceClass: .desktop),
            send: { _ in await enrolled.record(.pong) })

        for verb in [
            "agentLoginBegin", "appRequest", "appEvents", "composerTyping",
            "intelligenceResult", "intelligenceWorker",
        ] {
            #expect(await Self.logged(fixture, guest, verb), "\(verb)")
        }
        // A member's app request passes the backstop and reaches the host bridge, whose own
        // answer is not the guest refusal.
        let memberPeer = SyncAppMessagePeer(
            deviceID: fixture.member.deviceID, deviceName: "m", grantedScope: .control)
        do {
            try await fixture.adapter.handleAppRequest(
                SyncAppMessage(namespace: "com.example.app", body: .null), from: memberPeer)
        } catch let error as WireError {
            #expect(error.message != Self.refusal)
        } catch {}
        #expect(!(await Self.logged(fixture, fixture.member, "appRequest")))
        await fixture.node.stop()
    }

}

