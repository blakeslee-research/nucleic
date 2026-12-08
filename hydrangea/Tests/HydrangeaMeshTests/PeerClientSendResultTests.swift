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

    // MARK: PeerClient.sendCommand and respondRemoteApproval

    // MARK: PeerClient.sendRemoteInput (typing into a chat that runs on another Mac)

    // `.refused` is not driven here: an `AgentInput` is flat text, context and attachment parts,
    // so there is no content that nests past the wire's depth limit, and `SyncClient.send` (whose
    // `.refused` this call passes through unchanged) has no frame size limit. The pass-through
    // of `.refused` is covered in `HydrangeaClientSendResultTests` and `PeerSendFailureTests`.

}
