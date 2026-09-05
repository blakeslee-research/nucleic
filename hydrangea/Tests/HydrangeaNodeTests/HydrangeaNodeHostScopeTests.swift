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

actor NodeTestAppMessageDelegate: HydrangeaAppMessageDelegate {
    private(set) var requests: [(HydrangeaAppMessage, HydrangeaAppMessagePeer)] = []

    func handleAppRequest(
        _ message: HydrangeaAppMessage, from peer: HydrangeaAppMessagePeer
    ) async throws {
        requests.append((message, peer))
    }

    nonisolated func appEvents(
        for peer: HydrangeaAppMessagePeer
    ) -> AsyncStream<HydrangeaAppMessage> {
        AsyncStream { $0.finish() }
    }
}

/// Collects what a bridge pushes back at the initiating connection's `send`.
actor NodeTestHostMessageRecorder {
    private var messages: [HostMsg] = []

    func record(_ message: HostMsg) { messages.append(message) }
    func count() -> Int { messages.count }
}

@Suite("HydrangeaHostDelegate observation/control scope split")
struct HydrangeaNodeHostScopeTests {
    @Test("A full host witness populates both scopes with the same object")
    func fullWitnessPopulatesBothScopes() async {
        let delegate = NodeTestHostDelegate()
        let delegates = HydrangeaNode.Delegates(
            host: delegate,
            durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: nil)

        #expect(delegates.hostObservation as AnyObject === delegate)
        #expect(delegates.hostControl as AnyObject? === delegate)
    }

    @Test("An observation-only adopter configures a host with no control scope")
    func observationOnlyAdopterLeavesControlNil() async {
        let delegate = NodeTestObservationOnlyHostDelegate()
        let delegates = HydrangeaNode.Delegates(
            hostObservation: delegate,
            durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: nil)

        #expect(delegates.hostObservation as AnyObject === delegate)
        #expect(delegates.hostControl == nil)
    }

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

    @Test("Passing one object as both scopes matches the full-witness initializer")
    func scopeSeparatedInitializerAcceptsOneObject() async {
        let delegate = NodeTestHostDelegate()
        let delegates = HydrangeaNode.Delegates(
            hostObservation: delegate,
            hostControl: delegate,
            durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: nil)

        #expect(delegates.hostObservation as AnyObject === delegate)
        #expect(delegates.hostControl as AnyObject? === delegate)
    }

    @Test("An observation-only bridge still answers every read")
    func observationOnlyBridgeAnswersReads() async {
        let delegate = NodeTestObservationOnlyHostDelegate()
        let bridge = HydrangeaHostDelegateBridge(observation: delegate, control: nil)

        #expect(await bridge.hostInfo.hostID == "observation-only")
        #expect(await bridge.hostKind == .iphone)
        #expect(await bridge.sessionSummaries().isEmpty)
        #expect(await bridge.snapshot(SessionID(rawValue: "s-1"), sinceSeq: nil) == nil)
        #expect(await bridge.sessionDiff(SessionID(rawValue: "s-1")) == nil)
        #expect(await bridge.transcriptEvents(SessionID(rawValue: "s-1"), afterSeq: 0) == nil)

        for await _ in await bridge.broadcasts() {}
        #expect(await delegate.hostEventsCallCount() == 1)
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

    @Test("Absent control reports why rather than leaking the private error type's name")
    func absentControlErrorCarriesItsReason() async {
        let bridge = HydrangeaHostDelegateBridge(
            observation: NodeTestObservationOnlyHostDelegate(), control: nil)
        do {
            try await bridge.discard(SessionID(rawValue: "s-1"))
            Issue.record("control must not succeed without a witness")
        } catch {
            // The mesh reports a thrown control error to the peer as
            // `WireError(message: "\(error)")`, so the *interpolated* form — not merely
            // `localizedDescription` — is what has to carry the reason.
            #expect("\(error)".contains("does not offer remote control"))
        }
    }

    @Test("App messages fail closed without a delegate and forward unopened with one")
    func appMessagesUseTheirOptionalDelegate() async throws {
        let observation = NodeTestObservationOnlyHostDelegate()
        let peer = SyncAppMessagePeer(
            deviceID: "peer-1", deviceName: "Peer One", grantedScope: .control)
        let body = JSONValue.object([
            "future": .object(["nested": .array([.number(1), .bool(true)])])
        ])
        let message = SyncAppMessage(namespace: "com.example.fixture", body: body)

        let absent = HydrangeaHostDelegateBridge(
            observation: observation, control: nil, appMessages: nil)
        await #expect(throws: (any Error).self) {
            try await absent.handleAppRequest(message, from: peer)
        }

        let delegate = NodeTestAppMessageDelegate()
        let present = HydrangeaHostDelegateBridge(
            observation: observation, control: nil, appMessages: delegate)
        try await present.handleAppRequest(message, from: peer)

        let request = try #require(await delegate.requests.first)
        #expect(request.0.namespace == "com.example.fixture")
        #expect(request.0.body == body)
        #expect(request.1.deviceID == "peer-1")
        #expect(request.1.deviceName == "Peer One")
        #expect(request.1.grantedScope == .control)
    }

    @Test("A full witness bridged through the split routes control exactly as before")
    func fullWitnessBridgeRoutesControl() async throws {
        let delegate = NodeTestHostDelegate()
        let bridge = HydrangeaHostDelegateBridge(delegate: delegate)

        #expect(await bridge.hostInfo.hostID == "node-test-host")
        try await bridge.interrupt(SessionID(rawValue: "s-1"))
        try await bridge.renameSession(SessionID(rawValue: "s-1"), to: "ok")
    }
}
