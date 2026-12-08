import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import HydrangeaNode

/// Tenancy rule T3-15 on a node whose inbound pairing policy is auto-approve (`nucleicd`, or a
/// `hydrangead` configured so): a change of an already-pinned device's kind goes through
/// `SyncHostBridge.approveMacPairing` (`ConnectionHandler.helloWelcome`, `promotesKind`) and is
/// never answered by auto-approve, while a first pairing goes through `decideInboundPairing` and
/// stays automatic whatever kind the joiner declares (runner provisioning).
///
/// These tests drive the node's real bridge adapter, the object `helloWelcome` calls. A declined
/// answer is what the peer reads as `unauthorized` with `MeshPairing.declinedMessage`, and
/// `helloWelcome` upserts nothing on that path, so the pin keeps the kind it had.
@Suite("HydrangeaNode auto-approve and promotion to a Mac", .serialized)
struct AutoApprovePromotionTests {
    private static func pin(_ id: String, kind: PeerKind) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: id, staticPublicKey: Data(repeating: 7, count: 32),
            scope: .control, pairedAt: Date(timeIntervalSince1970: 1_704_164_000),
            kind: kind, capabilities: .none)
    }

    private static func autoApprovingNode(
        _ runtime: NodeTestRuntime
    ) -> HydrangeaNode {
        runtime.makeNode(
            enabled: [.lan], configure: { $0.inboundPairingPolicy = .autoApprove })
    }

    /// The one line the node writes when it declines a promotion.
    private static func declinedLine(_ id: String, pinnedAs kind: PeerKind) -> String {
        "pairing: promotion of \(id.prefix(8)) declined: pinned as \(kind.rawValue), "
            + "reconnects declaring another kind; auto-approve does not promote a device to a "
            + "Mac; a person must approve it on a Mac, or the device must be re-paired"
    }

    // MARK: (a) a promotion is declined

    @Test("An auto-approving node declines a paired device that reconnects declaring mac")
    func promotionIsDeclined() async throws {
        let runtime = NodeTestRuntime()
        let node = Self.autoApprovingNode(runtime)
        await node.start()
        let bridge = runtime.bridge(generation: 1)
        let store = runtime.store(generation: 1)
        // A window is open, as it is while a person is adding a device: auto-approve still must
        // not answer for the promotion, and nothing may be put to the person either.
        _ = try await node.openPairingWindow()

        let pins: [(String, PeerKind)] = [
            ("phone-pin-0001", .iphone),
            ("headless-pin-01", .headless),
            ("runner-pin-0001", .cloud),
        ]
        for (id, kind) in pins {
            let device = Self.pin(id, kind: kind)
            await store.upsert(device)
            let upsertsBefore = await store.recordedUpserts()

            let outcome = await bridge.approveMacPairing(
                deviceID: id, label: id, staticPublicKey: device.staticPublicKey)

            // The peer is refused exactly as if the person had answered no.
            #expect(outcome == .declined)
            // Nothing was put to the person, and the pin was not touched.
            #expect(await runtime.delegate.requests().isEmpty)
            #expect(await node.pendingInboundPairing == nil)
            #expect(await store.device(id)?.kind == kind)
            #expect(await store.recordedUpserts() == upsertsBefore)
            // The one log line says why.
            let lines = await node.diagnostics.logSnapshot().map(\.message)
            #expect(lines.filter { $0 == Self.declinedLine(id, pinnedAs: kind) }.count == 1)
        }
        await node.stop()
    }

    // MARK: (b) a first pairing stays automatic

    // MARK: (c) a node that asks, still asks

}
