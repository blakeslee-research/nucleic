import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaCore
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Decision aa: `SyncClient.send`, `PeerClient.sendCommand` and `PeerClient.respondRemoteApproval`
/// say whether a message went out (`.sent`), had no connection to go on (`.noSession`), or could
/// not be encoded and was withheld (`.refused`). The refused message is never delivered, and the
/// connection carries on.
@Suite struct PeerClientSendResultTests {
    private static func tooDeep(_ id: String) -> ClientMsg {
        .approvalRespond(
            ApprovalID(rawValue: id), .allow(updatedInput: DeepToolContentSyncTests.nested(70)))
    }

    private static func fitting(_ id: String) -> ClientMsg {
        .approvalRespond(ApprovalID(rawValue: id), .allow(updatedInput: ["answer": "yes"]))
    }

    // MARK: SyncClient.send on a real host connection

    /// A paired client on a hand-built handler whose server end the test can close.
    private struct ClientRig {
        let bridge: DeepContentBridge
        let host: SyncHost
        let client: SyncClient
        let serverChannel: MemoryChannel
        let recorder: EventRecorder
    }

    private static func clientRig() async throws -> ClientRig {
        let bridge = DeepContentBridge()
        let identity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: identity, bridge: bridge, store: store)
        try await host.start(listener: ManualListener())
        let payload = await host.beginPairing()
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        let handler = ConnectionHandler(
            connection: serverChannel, bridge: bridge, identity: identity, store: store, host: host)
        Task { await handler.run() }
        let client = SyncClient(
            channel: clientChannel, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "phone", deviceLabel: "phone",
            scopeClaim: .control)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
        return ClientRig(
            bridge: bridge, host: host, client: client, serverChannel: serverChannel,
            recorder: recorder)
    }

    @Test func syncClientSendReportsSentRefusedAndNoSession() async throws {
        let rig = try await Self.clientRig()
        // Sent: a message that fits.
        #expect(await rig.client.send(Self.fitting("fits-1")) == .sent)
        // Refused: an approval answer too deep for the wire. It is withheld, never altered.
        #expect(await rig.client.send(Self.tooDeep("deep-1")) == .refused)
        #expect(await rig.client.send(Self.fitting("fits-2")) == .sent)
        // Frames arrive in order, so once the second fitting answer has landed the deep one has
        // had every chance to: the host saw both fitting answers and never the refused one.
        let seen = await poll { () -> [String] in
            let ids = await rig.bridge.respondedApprovalIDs.map(\.rawValue)
            return ids.count == 2 ? ids : []
        }
        #expect(seen == ["fits-1", "fits-2"])
        #expect(await rig.client.refusalLineCount == 1)

        // No session once the connection is over: `disconnect()` ...
        await rig.client.disconnect()
        #expect(await rig.client.send(Self.fitting("late-1")) == .noSession)
        await rig.host.stop()
    }

    @Test func syncClientSendIsNoSessionOnceThePeerClosedTheConnection() async throws {
        let rig = try await Self.clientRig()
        #expect(await rig.client.send(.listSessions) == .sent)
        rig.serverChannel.close()
        _ = await rig.recorder.waitFor { if case .closed = $0 { return true } else { return false } }
        // `.closed` has been yielded, so the flag was set before it: a caller reacting to it
        // sees no session, not a frame handed to a dead channel.
        #expect(await rig.client.send(.listSessions) == .noSession)
        #expect(await rig.client.send(Self.tooDeep("deep-after-close")) == .noSession)
        await rig.host.stop()
    }

    // MARK: PeerClient.sendCommand and respondRemoteApproval

    /// A loopback dialer that can be told to refuse, so a dropped peer stays down.
    private final class GatedDialer: PeerDialer, @unchecked Sendable {
        let inner = LoopbackPeerDialer()
        private let lock = NSLock()
        private var refusing = false
        func route(host: String, to listener: ManualListener) { inner.route(host: host, to: listener) }
        func setRefusing(_ value: Bool) { lock.withLock { refusing = value } }
        func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
            if lock.withLock({ refusing }) { throw PeerDialError.unreachable("gated") }
            return try await inner.dial(endpoint)
        }
    }

    private struct MeshRig {
        let client: PeerClient
        let host: SyncHost
        let bridge: FakeSyncBridge
        let dialer: GatedDialer
        let hostID: String
    }

    private static func meshRig(pair: Bool = true) async throws -> MeshRig {
        let bridge = FakeSyncBridge(localAddresses: PeerAddresses(lanHint: "mac-a.local:41000"))
        let hostIdentity = DeviceIdentity()
        let listener = ManualListener()
        let host = SyncHost(
            identity: hostIdentity, bridge: bridge, store: InMemoryPairedDeviceStore(),
            dedupGrace: .milliseconds(50))
        try await host.start(listener: listener)
        let dialer = GatedDialer()
        dialer.route(host: "mac-a.local", to: listener)
        let identity = DeviceIdentity()
        let client = PeerClient(
            identity: identity, store: InMemoryPairedDeviceStore(), dialer: dialer,
            config: PeerClient.Config(
                deviceID: identity.hostID, deviceLabel: "Mac B",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        _ = await client.start()
        if pair {
            try await client.pair(
                with: (await host.beginPairing(lanHost: "mac-a.local", lanPort: 41000)).qrString())
            let connected = await poll {
                (await client.presences()).filter { $0.deviceID == hostIdentity.hostID && $0.connected }
            }
            #expect(!connected.isEmpty)
        }
        return MeshRig(
            client: client, host: host, bridge: bridge, dialer: dialer, hostID: hostIdentity.hostID)
    }

    /// Answers the host recorded, by approval id, from either of the bridge's two entry points.
    private static func answered(_ bridge: FakeSyncBridge) async -> [String] {
        await bridge.respondedApprovals.map { $0.0.rawValue }
            + bridge.resolvedOwnedApprovals.map { $0.0.rawValue }
    }

    @Test func sendCommandSaysSentRefusedAndNoSession() async throws {
        let rig = try await Self.meshRig()
        // Sent.
        #expect(await rig.client.sendCommand(.listSessions, to: rig.hostID) == .sent)
        #expect(await rig.client.sendCommand(Self.fitting("cmd-1"), to: rig.hostID) == .sent)
        // Refused: not delivered, and the connection carries on.
        #expect(await rig.client.sendCommand(Self.tooDeep("cmd-deep"), to: rig.hostID) == .refused)
        #expect(await rig.client.sendCommand(Self.fitting("cmd-2"), to: rig.hostID) == .sent)
        let seen = await poll { () -> [String] in
            let ids = await Self.answered(rig.bridge)
            return ids.count == 2 ? ids : []
        }
        #expect(seen == ["cmd-1", "cmd-2"])
        // No session: a device this client has no connection to.
        #expect(await rig.client.sendCommand(.listSessions, to: "nobody") == .noSession)
        #expect(await rig.client.sendCommand(Self.tooDeep("x"), to: "nobody") == .noSession)

        await rig.client.stop()
        await rig.host.stop()
    }

    @Test func respondRemoteApprovalSaysSentRefusedAndNoSession() async throws {
        let rig = try await Self.meshRig()
        let fine = Decision.allow(updatedInput: ["answer": "yes"])
        let deep = Decision.allow(updatedInput: DeepToolContentSyncTests.nested(70))
        #expect(await rig.client.respondRemoteApproval(
            ApprovalID(rawValue: "ans-1"), fine, on: rig.hostID) == .sent)
        #expect(await rig.client.respondRemoteApproval(
            ApprovalID(rawValue: "ans-deep"), deep, on: rig.hostID) == .refused)
        #expect(await rig.client.respondRemoteApproval(
            ApprovalID(rawValue: "ans-2"), .deny(reason: nil), on: rig.hostID) == .sent)
        let seen = await poll { () -> [String] in
            let ids = await Self.answered(rig.bridge)
            return ids.count == 2 ? ids : []
        }
        // The refused answer was never delivered.
        #expect(seen == ["ans-1", "ans-2"])
        #expect(await rig.client.respondRemoteApproval(
            ApprovalID(rawValue: "ans-3"), fine, on: "nobody") == .noSession)

        await rig.client.stop()
        await rig.host.stop()
    }

    @Test func beforeAnyConnectionBothCallsAreNoSession() async throws {
        let rig = try await Self.meshRig(pair: false)
        #expect(await rig.client.sendCommand(.listSessions, to: rig.hostID) == .noSession)
        #expect(await rig.client.respondRemoteApproval(
            ApprovalID(rawValue: "a"), .allow(updatedInput: nil), on: rig.hostID) == .noSession)
        await rig.client.stop()
        await rig.host.stop()
    }

    @Test func afterTheConnectionDropsBothCallsAreNoSessionAndNothingReachesTheHost() async throws {
        let rig = try await Self.meshRig()
        #expect(await rig.client.sendCommand(Self.fitting("before-drop"), to: rig.hostID) == .sent)
        let landed = await poll { () -> [String] in
            let ids = await Self.answered(rig.bridge)
            return ids.count == 1 ? ids : []
        }
        #expect(landed == ["before-drop"])

        // The peer drops and cannot be redialled. Wait until the client itself reports the peer
        // as down, so what follows does not race the drop: from then on there is no connection
        // to send on, and the calls must say so rather than answer `.sent`.
        rig.dialer.setRefusing(true)
        rig.dialer.inner.lastChannel?.close()
        let down = await poll { () -> [Bool] in
            let mine = await rig.client.presences().filter { $0.deviceID == rig.hostID }
            return mine.contains { !$0.connected } ? [true] : []
        }
        #expect(down == [true], "the client should notice the dropped connection")

        #expect(await rig.client.sendCommand(Self.fitting("after-drop-1"), to: rig.hostID) == .noSession)
        #expect(await rig.client.respondRemoteApproval(
            ApprovalID(rawValue: "after-drop-2"), .allow(updatedInput: nil), on: rig.hostID)
            == .noSession)
        // A message reported as not sent was not delivered: the host only ever saw the first.
        try await Task.sleep(for: .milliseconds(100))
        #expect(await Self.answered(rig.bridge) == ["before-drop"])

        await rig.client.stop()
        await rig.host.stop()
    }

    @Test func afterStopBothCallsAreNoSession() async throws {
        let rig = try await Self.meshRig()
        #expect(await rig.client.sendCommand(.listSessions, to: rig.hostID) == .sent)
        await rig.client.stop()
        #expect(await rig.client.sendCommand(.listSessions, to: rig.hostID) == .noSession)
        #expect(await rig.client.respondRemoteApproval(
            ApprovalID(rawValue: "a"), .allow(updatedInput: nil), on: rig.hostID) == .noSession)
        await rig.host.stop()
    }

    // MARK: PeerClient.sendRemoteInput (typing into a chat that runs on another Mac)

    /// The texts the host's bridge was handed as session input, in arrival order.
    private static func inputTexts(_ bridge: FakeSyncBridge) async -> [String] {
        await bridge.sentInputs.compactMap { $0.1.plainText }
    }

    // `.refused` is not driven here: an `AgentInput` is flat text, context and attachment parts,
    // so there is no content that nests past the wire's depth limit, and `SyncClient.send` (whose
    // `.refused` this call passes through unchanged) has no frame size limit. The pass-through
    // of `.refused` is covered in `HydrangeaClientSendResultTests` and `PeerSendFailureTests`.

    @Test func sendRemoteInputSaysSentAndTheHostReceivesItInOrder() async throws {
        let rig = try await Self.meshRig()
        let sessionID = SessionID.generate()
        #expect(await rig.client.sendRemoteInput(
            AgentInput(text: "first"), to: sessionID, on: rig.hostID) == .sent)
        #expect(await rig.client.sendRemoteInput(
            AgentInput(text: "second"), to: sessionID, on: rig.hostID) == .sent)
        let seen = await poll { () -> [String] in
            let texts = await Self.inputTexts(rig.bridge)
            return texts.count == 2 ? texts : []
        }
        #expect(seen == ["first", "second"])
        #expect(await rig.bridge.sentInputs.allSatisfy { $0.0 == sessionID })

        await rig.client.stop()
        await rig.host.stop()
    }

    @Test func sendRemoteInputToADeviceWithNoConnectionIsNoSession() async throws {
        let rig = try await Self.meshRig()
        #expect(await rig.client.sendRemoteInput(
            AgentInput(text: "nobody home"), to: SessionID.generate(), on: "nobody") == .noSession)
        // And before any connection to the host exists.
        let unpaired = try await Self.meshRig(pair: false)
        #expect(await unpaired.client.sendRemoteInput(
            AgentInput(text: "too early"), to: SessionID.generate(), on: unpaired.hostID)
            == .noSession)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await Self.inputTexts(rig.bridge).isEmpty)
        #expect(await Self.inputTexts(unpaired.bridge).isEmpty)

        await unpaired.client.stop()
        await unpaired.host.stop()
        await rig.client.stop()
        await rig.host.stop()
    }

    @Test func sendRemoteInputAfterTheConnectionDropsIsNoSessionAndNothingReachesTheHost() async throws {
        let rig = try await Self.meshRig()
        let sessionID = SessionID.generate()
        #expect(await rig.client.sendRemoteInput(
            AgentInput(text: "before-drop"), to: sessionID, on: rig.hostID) == .sent)
        let landed = await poll { () -> [String] in
            let texts = await Self.inputTexts(rig.bridge)
            return texts.count == 1 ? texts : []
        }
        #expect(landed == ["before-drop"])

        rig.dialer.setRefusing(true)
        rig.dialer.inner.lastChannel?.close()
        let down = await poll { () -> [Bool] in
            let mine = await rig.client.presences().filter { $0.deviceID == rig.hostID }
            return mine.contains { !$0.connected } ? [true] : []
        }
        #expect(down == [true], "the client should notice the dropped connection")

        #expect(await rig.client.sendRemoteInput(
            AgentInput(text: "after-drop"), to: sessionID, on: rig.hostID) == .noSession)
        try await Task.sleep(for: .milliseconds(100))
        // A message reported as not sent was not delivered.
        #expect(await Self.inputTexts(rig.bridge) == ["before-drop"])

        await rig.client.stop()
        await rig.host.stop()
    }

    @Test func sendRemoteInputAfterStopIsNoSession() async throws {
        let rig = try await Self.meshRig()
        await rig.client.stop()
        #expect(await rig.client.sendRemoteInput(
            AgentInput(text: "late"), to: SessionID.generate(), on: rig.hostID) == .noSession)
        await rig.host.stop()
    }
}
