import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

/// A §5.11 phone-profile adopter: it can render the mesh and cannot drive it. Conforming to the
/// observation scope alone is the compile-time claim this suite exists to keep true — if the split
/// ever regresses to one flat protocol, this type stops compiling.
actor NodeTestObservationOnlyHostDelegate: HydrangeaHostObservationDelegate {
    private var eventsCalls = 0

    func hostSnapshot() async -> HydrangeaHostSnapshot {
        HydrangeaHostSnapshot(
            hostInfo: HostInfo(hostID: "observation-only", hostName: "Observation Only"),
            hostKind: .iphone,
            capabilities: WireCapabilities(
                canModifyToolInput: false,
                allowAlwaysScopes: []),
            modelCatalog: .empty,
            intelligenceCatalog: .empty)
    }

    func sessionSummaries() async -> [WireSessionSummary] { [] }
    func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? { nil }
    func dashboardSnapshot() async -> DashboardSnapshot { .empty }
    func sessionDiff(_ id: SessionID) async -> WireSessionDiff? { nil }
    func transcriptBatch(_ id: SessionID, afterSeq: UInt64) async -> HydrangeaTranscriptBatch? {
        nil
    }

    func hostEvents() async -> AsyncStream<HydrangeaHostEvent> {
        eventsCalls += 1
        return AsyncStream { continuation in continuation.finish() }
    }

    func hostEventsCallCount() -> Int { eventsCalls }
}

/// Collects what a bridge pushes back at the initiating connection's `send`.
actor NodeTestHostMessageRecorder {
    private var messages: [HostMsg] = []

    func record(_ message: HostMsg) { messages.append(message) }
    func count() -> Int { messages.count }
}

@Suite("HydrangeaHostDelegate observation/control scope split")
struct HydrangeaNodeHostScopeTests {
    @Test("A nil transfer delegate masks advertised transfer capabilities")
    func nilTransferDelegateMasksTransferCapabilities() async {
        let advertised = WireCapabilities(
            canModifyToolInput: true,
            allowAlwaysScopes: [],
            canReceiveSessionTransfer: true,
            canTransferOnRequest: true)
        let bridge = HydrangeaHostDelegateBridge(
            delegate: NodeTestHostDelegate(advertisedCapabilities: advertised))
        let runtime = NodeTestRuntime(hostBridge: bridge)
        let node = runtime.makeNode(enabled: [.lan])

        await node.start()
        let capabilities = await runtime.bridge(generation: 1).capabilities

        #expect(capabilities.canReceiveSessionTransfer == false)
        #expect(capabilities.canTransferOnRequest == false)
        await node.stop()
    }

    @Test("An observation-only bridge fails control closed instead of acting")
    func observationOnlyBridgeFailsControlClosed() async {
        let bridge = HydrangeaHostDelegateBridge(
            observation: NodeTestObservationOnlyHostDelegate(), control: nil)
        let session = SessionID(rawValue: "s-1")

        await #expect(throws: (any Error).self) { try await bridge.interrupt(session) }
        await #expect(throws: (any Error).self) { try await bridge.discard(session) }
        await #expect(throws: (any Error).self) {
            try await bridge.renameSession(session, to: "nope")
        }
        await #expect(throws: (any Error).self) {
            try await bridge.setFavorite(session, true)
        }
        // The deprecated credential block is non-throwing on `SyncHostBridge`; absent control
        // answers it emptily rather than inventing credential state.
        #expect(await bridge.providerAuthStatuses().isEmpty)
        await bridge.cancelAgentLogin(requestID: "request-1")

        // `beginAgentLogin` is the one control member with bespoke absent-control handling — a
        // `guard let` that returns before any task is spawned — so it must come back having
        // pushed nothing at the initiating connection.
        let sent = NodeTestHostMessageRecorder()
        await bridge.beginAgentLogin(
            WireAgentLoginBegin(requestID: "login-1", provider: .claude),
            from: "device-1",
            send: { await sent.record($0) })
        #expect(await sent.count() == 0)
    }

}
